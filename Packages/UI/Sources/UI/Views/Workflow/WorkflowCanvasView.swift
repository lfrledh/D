import AppKit
import DWorkbench
import Foundation
import Observation
import SwiftUI

/// Per-mounted-canvas camera. Only the surface and zoom control observe zoom;
/// navigation bookkeeping does not invalidate the libraries or workspace shell.
@MainActor @Observable
private final class WorkflowCanvasCameraPresentation {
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
private struct WorkflowCanvasCameraScope<Content: View>: View {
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

private struct WorkflowCanvasFitScope<Content: View>: View {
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
private struct WorkflowCornerToolsPlacement<Content: View>: View {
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

@MainActor
func workflowText(
    _ store: UILanguageStore?,
    _ key: String,
    fallback: String = "",
    arguments: [String: String] = [:]
) -> String {
    let language = store ?? WorkflowLanguageDefaults.chinese
    if let video = VideoImportDiagnostic(key, arguments) { return video.summary(language) }
    func resolve(_ values: [String: String], depth: Int) -> [String: String] {
        guard depth < 8 else { return values }
        var result = values
        for name in ["cause", "additionalCause"] {
            guard let cause = values[name + "Code"] else { continue }
            let prefix = name + "."
            let nested = values.reduce(into: [String: String]()) { result, item in
                if item.key.hasPrefix(prefix) { result[String(item.key.dropFirst(prefix.count))] = item.value }
            }
            result[name] = VideoImportDiagnostic(cause, nested)?.summary(language) ?? language.text(cause, fallback: language.sourceFallback(cause, fallback: "—"),
                arguments: resolve(nested, depth: depth + 1))
        }
        return result
    }
    return language.text(key, fallback: language.sourceFallback(key, fallback: fallback.isEmpty ? "—" : fallback), arguments: resolve(arguments, depth: 0))
}

@MainActor private enum WorkflowLanguageDefaults { static let chinese = UILanguageStore(preferredLanguages: ["zh-Hans"]) }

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
    @Environment(\.quickCanvasNotice) private var quickNotice
    @Environment(\.workbenchSaveAction) private var sharedSaveCommand
    private let controller: WorkflowController
    private let nodeTags: ModelNodeTagStore
    private let metadata: SharedLibraryStore?
    private let onTextModel: () -> Void
    private let onImageModel: () -> Void
    private let onManageModels: () -> Void
    private let onNestedModel: (WorkflowController.ScopedSelection) -> Void
    private let onAdditionalModel: (WorkflowModelKind) -> Void
    private let onImport: (UUID) -> Void
    private let onRecord: (UUID) -> Void
    private let onImportAsset: () -> Void
    private let onDropFile: (URL) async -> Bool
    private let onDropCanvasFile: @MainActor (URL, CGPoint) async -> Bool
    private let onQuickUse: ((WorkflowNode) -> Void)?
    private let libraryContent: ((WorkflowCanvasLibraryMode, @escaping () -> CGPoint?, @escaping () -> Void) -> AnyView)?
    private let libraryHeaderContent: ((WorkflowCanvasLibraryMode) -> AnyView)?
    private let libraryProjectName: String
    private let onSharedAssetDrop: ((UUID, UUID?, UUID, CGPoint, WorkflowCanvasInsertionTarget) -> Bool)?
    private let acceptsLegacyAsset: ((UUID, UUID) -> Bool)?
    private let onDestination: () -> Void
    private let onPublishText: () -> Void
    @Environment(\.workbenchNavigationSource) private var navigationSource
    private let publishDocumentDescription: String?
    private var onExpandLibrary: ((WorkflowCanvasLibraryMode, WorkflowLibraryContext?, @escaping () -> Void, WorkflowContainerNavigation) -> Void)? = nil
    private let destinationEnabled: Bool
    private let onReturnText: (WorkflowAssetReference) -> Void
    private let captureControls: AnyView
    private var nodeSizeObserver: ((UUID, CGSize) -> Void)?
    private var portCenterObserver: (([WorkflowPortIdentity: CGPoint]) -> Void)?
    private var viewportLockObserver: ((Bool) -> Void)?
    private var scrollObserver: ((WorkflowCanvasViewContext, WorkflowCanvasScrollObservation) -> Void)?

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

    @Environment(\.workbenchContentVisible) private var contentVisible
    @Environment(\.dLanguageStore) private var languageStore

    @Environment(\.chatDisplayPreferences) private var displayPreferences
    @Environment(\.colorScheme) private var colorScheme
    private var palette: WorkbenchPalette { displayPreferences.resolvedAppearance.palette(for: colorScheme) }
    @State private var runDockWidth: CGFloat = 0
    @State private var dockStackHeight = WorkbenchDesign.Height.runDock + 16
    @State private var cornerToolsTop: CGFloat?
    @State private var captureWidth: CGFloat = 0
    @State private var nodeToolDetails: WorkflowFixedToolPresentation?
    @State private var filterInspector: WorkflowFilterInspectorProjection?
    @State private var commandScope = WorkbenchCommandScope()
    @State private var narrowLibrary = false
    @Environment(\.workbenchSidebars) private var sharedSidebars
    private var sidebars: WorkbenchSidebarState { sharedSidebars ?? overlayState }
    @State private var runSettingsVisible = false
    @State private var runOptions = WorkflowWorkspaceRunOptions()
    @State private var recordsDetail = false
    @State private var reviewTarget: WorkflowCallReference?
    @State private var visitedRecords = false
    @State private var visitedRecordsDetail = false
    @State private var overlayState = WorkbenchSidebarState(leading: true, trailing: true)
    private var showLibrary: Bool { get { sidebars.trailing } nonmutating set { sidebars.trailing = newValue } }
    @Environment(\.workflowViewerModel) private var viewerModel
    @State private var resourceCategory:WorkflowResourceCategory = .all
    @State private var planInputLabels:[UUID:String]=[:]
    @State private var visitedResources:Set<WorkflowResourceCategory>=[.all]
    @State private var resourceContext:WorkflowLibraryContext?
    @State private var returnResourceCategory: WorkflowResourceCategory?
    @State private var activityVisible=false
    @State private var workspaceDraft:WorkflowWorkspaceRunDraft?
    @State private var pendingHistoryRetry:WorkflowCallReference?
    @State private var panelsState = WorkflowWorkspacePanels()
    @State private var visitedPreparation: Set<WorkflowWorkspacePanels.Preparation> = [.models]
    @State private var visitedOutput: Set<WorkflowWorkspacePanels.Output> = [.overview]
    private var showInspector: Bool { get { sidebars.leading } nonmutating set { sidebars.leading = newValue } }
    @State private var camera = WorkflowCanvasCameraPresentation()
    @State private var canvasTool: WorkflowCanvasTool = .pointer
    @State private var measuredCardSizes: [UUID: CGSize] = [:]
    @State private var navigationRequest: WorkflowCanvasNavigationRequest?
    @State private var viewportInteractionLocked = false
    @FocusState private var workspaceKeyboardFocused: Bool
    @State private var localViewStates = WorkflowCanvasViewStateStore()
    private var persistedViewStates: WorkflowCanvasViewStateStore?
    private var viewStates: WorkflowCanvasViewStateStore { persistedViewStates ?? localViewStates }
    @State private var pendingConnection: WorkflowPendingConnection?
    @State private var selectedConnectionID: UUID?
    @State private var runPreview: WorkflowRunPreview?
    @State private var pendingTextFocus: UUID?
    @State private var runTarget: WorkflowRunTarget?
    @State private var runRange = 0
    @State private var scopePresentation: WorkflowScopePresentation?
    @State private var extractSelection = false
    @State private var toolsPresented = false
    @State private var interfacePresented = false
    @State private var portLegendPresented = false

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
    private var containerNavigation: WorkflowContainerNavigation {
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

    private var canvasMenuContext: String {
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

    private func continuationStrip(_ note: QuickCanvasNotice, name: String) -> some View {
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

    @Environment(\.workbenchNavigationTop) private var navigationTop
    @Environment(\.workbenchNavigationModeWidth) private var navigationModeWidth
    @Environment(\.workbenchWindowControlSize) private var windowControlSize
    private static let canvasInset: CGFloat = 16
    private func panels(height: CGFloat, width: CGFloat) -> some View {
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

    private func text(_ key: String, _ fallback: String) -> String {
        workflowText(languageStore, key)
    }
    private var selectedNodes: [WorkflowNode] {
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
              let target = controller.modelSelectionTarget(nodeID: id), target.canChangeModel,
              controller.allowsSelection(target) else { return }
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

    private func planNodeRange(_ id: UUID, mode: Int) {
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
    private func retained<V: View>(_ content: V, visible: Bool, id: String) -> some View {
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
    private func manageCustomNodes() { extractSelection = false; toolsPresented = true }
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
    private func revealLibrary(_ context: WorkflowLibraryContext) {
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
    private var selectedResultRun: WorkflowRun? { controller.runs.first { $0.id == panelsState.runID } }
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
    private var outputPanel: some View {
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
                                    Button(port,systemImage:"arrow.up.right.square") { openValue(value,.init(address:record.address,stepID:record.id),record.step.node.title+" · "+port, port: port, side: .input) }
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

    private var bodyBreadcrumb: String {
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
    private var runContext: WorkflowRunTarget.Context { .init(controller) }
    private var validRunTarget: WorkflowNode? {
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
    private func setRunTarget(_ id: UUID) {
        guard controller.graph?.nodes.contains(where: { $0.id == id }) == true else { return }
        runTarget = WorkflowRunTarget(context: runContext, nodeID: id)
        viewStates.rememberTarget(id, for: viewContext)
        runPreview = nil;workspaceDraft=nil;planInputLabels=[:];runOptions.choices=[:]
    }
    private func setRunRange(_ value:Int) {
        runRange=value;runPreview=nil;workspaceDraft=nil;planInputLabels=[:];runOptions.choices=[:]
    }
    private var recoveryRuns: [WorkflowRun] {
        controller.runs.reversed().filter { WorkflowCanvasPresentation.canResume($0.status) }
    }
    private var recoveryRun: WorkflowRun? {
        if let selectedResultRun, WorkflowCanvasPresentation.canResume(selectedResultRun.status) { return selectedResultRun }
        return recoveryRuns.count == 1 ? recoveryRuns.first : nil
    }
    private var canvasCommands: WorkbenchCanvasCommands {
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
        return commands
    }
    private func userChangedZoom() {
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
    private struct SavingTarget: Hashable { let run: UUID; let stage: UUID? }
    private var pendingSavingTargets: Set<SavingTarget> {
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
    private var portLegend: some View {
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
    private func dockSummary(pendingCount: Int) -> String {
        if controller.isRunning { return runningSummary(fallback: dockText("running")) }
        if controller.hasPendingSaves { return controller.hasSaveFailure ? workflowText(languageStore, "workflow.save.failed") : dockText("savePending") }
        let pausedQueues = WorkflowDockRecovery.pausedQueues(controller)
        if let stage = pausedQueues.first {
            return dockText("paused") + " · " + (pausedQueues.count == 1 ? WorkflowHumanPresentation.stage(stage, language: languageStore) : String(pausedQueues.count))
        }
        if pendingCount > 0 { return dockText("waiting") + " · \(pendingCount)" }
        if let run = recoveryRun, run.planCheckpoint?.state == .paused { return dockText("paused") + " · " + run.graph.name }
        if reviewedRun != nil { return workflowText(languageStore, "close04.run.allReviewed") }
        guard let target = validRunTarget else {
            return workflowText(languageStore, controller.graph?.nodes.isEmpty == false ? "workflow.start.choose" : "workflow.start.empty")
        }
        if let progress = controller.progressPresentation, progress.code == "runSaved" {
            return workflowProgressText(progress, language: languageStore)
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
    private var runDock: some View {
        let pending = pendingCalls
        let summary = dockSummary(pendingCount: pending.count)
        let minimumScale = min(1, WorkbenchDesign.Font.body / CGFloat(displayPreferences.textPointSize))
        return HStack(spacing: WorkbenchDesign.Space.compactInset) {
            Text(summary).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail).lineLimit(1)
                .help(controller.progressPresentation?.showsLowMemory == true ? workflowText(languageStore, "memory.runningHelp") : summary)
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
    private var runSettings: some View {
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
    private var recordsPanel: some View {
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

    private func cornerTools(targetWidth: CGFloat) -> some View {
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

    @ViewBuilder private func recoveryActions(_ run: WorkflowRun) -> some View {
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

    private func inspectPending(_ run: WorkflowRun, call: WorkflowPlanCallRecord) {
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
                Label(ChatErrorText.display(reason, code: controller.readOnlyCode, arguments: controller.readOnlyArguments ?? [:], language: languageStore), systemImage: "lock.fill")
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("workflow-read-only")
            }
            if controller.isSaving {
                ProgressView().controlSize(.small)
                Text(workflowText(languageStore, "workflow.status.savingNow"))
            } else if controller.isRunning {
                ProgressView().controlSize(.small)
                Text(runningSummary(fallback: workflowText(languageStore, "workflow.status.runningNow")))
                    .help(controller.progressPresentation?.showsLowMemory == true ? workflowText(languageStore, "memory.runningHelp") : "")
            } else if !controller.progressMessage.isEmpty || controller.progressPresentation != nil {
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

    private var viewContext: WorkflowCanvasViewContext {
        WorkflowCanvasViewContext(projectID: controller.projectID, rootGraphID: controller.rootGraph?.id,
            bodyPath: controller.bodyPath.map(WorkflowCanvasBodyLocation.init), instanceID: controller.projectInstanceID)
    }

    private func rememberViewContext() {
        guard camera.owner == ObjectIdentifier(controller), camera.context == viewContext,
              camera.restoredOwner == ObjectIdentifier(controller), camera.restoringCenter == nil else { return }
        viewStates.capture(zoom: camera.zoom, rawVisibleCenter: camera.visibleCenter,
            selectedNodeID: controller.selectedNodeID, for: viewContext)
    }

    private var libraryInsertionPoint: () -> CGPoint? {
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

    private func fitNewGraphIfMeasured() {
        guard let pending = camera.pendingFirstFit, pending == viewContext,
              let width = camera.viewport?.surfaceWidth, let graph = controller.graph,
              graph.nodes.allSatisfy({ measuredCardSizes[$0.id] != nil }) else { return }
        fitAllNodes(targetWidth: width, initial: true)
    }

    private func fitAllNodes(targetWidth: CGFloat, initial: Bool = false) {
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

    private func restoreInitialViewContext() {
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

    private func restoreViewContext(_ context: WorkflowCanvasViewContext, firstOpen: Bool = false) {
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

    private var isReadOnly: Bool {
        !WorkflowCanvasPresentation.allowsMutation(readOnlyReason: controller.readOnlyReason)
    }

    private func guarded(_ callback: @escaping () -> Void) -> () -> Void {
        { guard !isReadOnly else { return }; callback() }
    }

    private func presentPlan(nodeID: UUID, only: Bool) {
        setRunTarget(nodeID);runRange=only ? 1:0;presentWorkspacePlan(nodeID,mode:runRange)
    }
    private var currentPlanMarks:[UUID:WorkflowPlanMark] {
        guard let draft=workspaceDraft,draft.isCurrent(in:controller) else { return [:] }
        return draft.marks(batch: runOptions.batch).mapValues { $0 }.reduce(into:[:]) { result,item in
            var mark=item.value;mark.historicalLabel=planInputLabels[item.key];result[item.key]=mark
        }
    }
    private func presentWorkspacePlan(_ node:UUID,mode:Int) {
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
        catch { controller.reportIssue(error as? WorkflowIssue ?? WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")); workspaceDraft=nil; activityVisible=true; recordsDetail=false; runSettingsVisible=false }
    }
    private func openValue(_ value:WorkflowValue,_ call:WorkflowCallReference,_ title:String, port: String? = nil, side: WorkflowViewerValueSide = .output) {
        guard let viewerModel,viewerModel.projectSession.workflow === controller else { return }
        do { try viewerModel.viewers.open(.init(title:title,subtitle:controller.runs.first { $0.id == call.address.runID }.map { WorkflowHumanPresentation.run($0,in:controller.runs,stages:controller.batchStages,language:languageStore) } ?? "",value:value,call:call,port:port,side:side,usesCallTitle: true),model:viewerModel,language:languageStore) }
        catch { controller.reportIssue(error as? WorkflowIssue ?? WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")) }
    }
    private func openCall(_ run:WorkflowRun,record:WorkflowPlanCallRecord) {
        let port=record.step.outputs.keys.sorted().first
        let value=port.flatMap { record.step.outputs[$0] } ?? record.step.humanTask.map { WorkflowValue.data($0.materials) } ?? .data(.text(""))
        openValue(value,.init(address:record.address,stepID:record.id),WorkflowHumanPresentation.name(record.step.node,in:WorkflowHumanPresentation.nodes(in:run),language:languageStore), port: port, side: port == nil ? .materials : .output)
    }

}

private struct WorkflowFixedToolPresentation: Identifiable {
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
                                 report: @escaping @MainActor (WorkflowIssue) -> Void) -> WorkbenchMenuRows {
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

private struct WorkflowNodeInspector: View {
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
                    identity(node, model: model)
                    WorkflowRegistrationView(node: node, controller: controller)
                    if node.operationID == "d.video.generate", let graph = controller.graph,
                       let target = WorkflowVideoPresetAction(node: node, graph: graph) {
                        videoPresets(target)
                    }
                    if node.operationID == "d.music.generate" {
                        musicCapabilities
                    }
                    parameters(node, model: model)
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

    private func identity(_ node: WorkflowNode, model: WorkflowInspectorModel) -> some View {
        WorkflowInspectorSection(workflowText(languageStore, "workflow.section.node")) {
            let resolved = WorkflowNodeIdentity.resolve(node: model.headingNode,
                definition: controller.registry.definition(for: node, tools: controller.tools),
                modelChoices: controller.modelChoices, assets: controller.availableAssets,
                tools: controller.tools, language: languageStore)
            if let definition = controller.registry.definition(for: node, tools: controller.tools) {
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
                let visible = definition.fields.filter {
                    WorkflowParameterPresentation.isVisible($0, node: node, hasReferenceImages: hasReferences)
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
            .qwenSamplingField(field, operationID: node.operationID, owner: node.id.uuidString, focus: samplingFocus)
        QwenBudgetDescription(node: node, field: field)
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
                                   values: step.outputs, operationID: node.operationID, portsAreInputs: false,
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
                                   values: step.inputs, operationID: node.operationID, portsAreInputs: true,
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
                            WorkflowStepValues(title: workflowText(languageStore, "workflow.port.outputs"), values: call.step.outputs, operationID: call.step.node.operationID, portsAreInputs: false, controller: controller, onReturnText: onReturnText, allowsReturn: !readOnly, metadata: metadata)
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
                        throw WorkflowIssue(workflowText(languageStore, "state.failure.modelLibraryUnavailable"),
                                            code: "state.failure.modelLibraryUnavailable")
                    }
                    _ = try await owner.selectWorkflowInstallation(id: installation) { choice in
                        try owner.checkWorkflowModelSelection(target: target, controller: controller)
                        let current = try controller.validateAutomaticModel(selection, for: target)
                        guard choice.id == current, choice.kind == target.kind else {
                            throw WorkflowIssue(workflowText(languageStore, "workflow.issue.modelIdentityMismatch"),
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
                    WorkflowTechnicalDetails(value: reference.id.uuidString + "\n" + reference.digest)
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
                                    WorkflowTechnicalDetails(value: output.nodeID.uuidString + "." + output.port)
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
                                    WorkflowTechnicalDetails(value: node.operationID + "\n" + node.id.uuidString)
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
                    } else {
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

/// A rendered inspector action owns the exact graph revision and node value that produced it.
/// Re-evaluating the snapshot at invocation prevents an old SwiftUI action from replacing newer edits.
struct WorkflowVideoPresetAction: Equatable {
    let graphID: UUID
    let revision: UUID
    let node: WorkflowNode

    init?(node: WorkflowNode, graph: WorkflowGraph) {
        guard node.operationID == "d.video.generate",
              graph.nodes.first(where: { $0.id == node.id }) == node else { return nil }
        graphID = graph.id
        revision = graph.revision
        self.node = node
    }

    func replacement(in graph: WorkflowGraph, preset: WorkflowVideoPreset) -> WorkflowNode? {
        guard graph.id == graphID, graph.revision == revision,
              graph.nodes.first(where: { $0.id == node.id }) == node else { return nil }
        return preset.applying(to: node)
    }
}

private struct WorkflowFieldEditor: View {
    let field: WorkflowFieldDefinition
    let operationID: String
    let nodeID: UUID
    @Binding var pendingTextFocus: UUID?
    @FocusState private var editingText: Bool
    let timingText: Binding<String?>?
    let modelIdentity: String?
    let value: WorkflowScalar
    let readOnly: Bool
    let modelName: String?
    let onChange: (WorkflowScalar) -> Void
    @Environment(\.dLanguageStore) private var languageStore

    private var title: String {
        WorkflowCanvasPresentation.fieldTitle(operationID: operationID, field: field, language: languageStore)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout.weight(.medium))
            if let modelName {
                HStack {
                    Text(modelName)
                        .font(.system(size: 13, weight: .medium))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                editor
            }
        }
        .help(WorkflowCanvasPresentation.fieldHelp(operationID: operationID, field: field, language: languageStore) ?? "")
        .accessibilityIdentifier("workflow-field-\(field.id)")
    }

    @ViewBuilder
    private var editor: some View {
        switch field.kind {
        case .text(let multiline):
            if multiline {
                TextEditor(text: textBinding)
                    .focused($editingText)
                    .onChange(of: pendingTextFocus, initial: true) { _, id in
                        guard id == nodeID, field.id == "text", !readOnly else { return }
                        editingText = true
                        pendingTextFocus = nil
                    }
                    .font(.body)
                    .frame(minHeight: 72)
                    .workbenchInputSurface()
                    .disabled(readOnly)
            } else {
                TextField(title, text: textBinding).disabled(readOnly)
            }
        case .integer:
            if let timingText {
                // A formatted integer binding alone cannot report cleared or unfinished input.
                TextField(title, text: Binding(
                    get: { timingText.wrappedValue ?? value.integer.map { String($0) } ?? "" },
                    set: { text in
                        timingText.wrappedValue = text
                        if let number = Int(text) { onChange(.integer(number)) }
                    }
                ))
                .disabled(readOnly)
                .focused($editingText)
                .onSubmit { timingText.wrappedValue = nil }
                .onChange(of: editingText) { _, focused in
                    if !focused { timingText.wrappedValue = nil }
                }
                .onChange(of: value) { _, updated in
                    if let text = timingText.wrappedValue, Int(text) != updated.integer {
                        timingText.wrappedValue = nil
                    }
                }
                .id(nodeID)
            } else {
                TextField(title, value: integerBinding, format: .number).disabled(readOnly)
            }
        case .decimal:
            TextField(title, value: decimalBinding, format: .number).disabled(readOnly)
        case .flag:
            Toggle(title, isOn: flagBinding).labelsHidden().disabled(readOnly)
        case .choice(let choices):
            WorkbenchPicker(title, selection: textBinding) {
                WorkbenchChoiceForEach(choices, id: \.self) { option in
                    WorkbenchChoice(WorkflowCanvasPresentation.choiceTitle(fieldID: field.id, value: option, language: languageStore), value: option)
                        .disabled(field.id == "loadingStrategy" && WorkflowModelRoutes.rejectsTextLoading(modelIdentity: modelIdentity, strategy: option))
                }
            }
            .labelsHidden()
            .disabled(readOnly)
            if ["loadingStrategy", "memoryStrategySelection"].contains(field.id) {
                Text(workflowText(languageStore, value.string == "automatic" ? "memory.automaticHelp" : "memory.fixedHelp"))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            }
            if field.id == "loadingStrategy", WorkflowModelRoutes.rejectsTextLoading(modelIdentity: modelIdentity, strategy: "ssdLayered") {
                Text(workflowText(languageStore, "workflow.loading.quantizedRestriction"))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(value.string == "ssdLayered" ? .orange : .secondary)
            }
        }
    }

    private var textBinding: Binding<String> {
        Binding(get: { value.string ?? "" }, set: { onChange(.text($0)) })
    }
    private var integerBinding: Binding<Int> {
        Binding(get: { value.integer ?? 0 }, set: { onChange(.integer($0)) })
    }
    private var decimalBinding: Binding<Double> {
        Binding(get: { value.decimal ?? 0 }, set: { onChange(.decimal($0)) })
    }
    private var flagBinding: Binding<Bool> {
        Binding(get: { value.flag ?? false }, set: { onChange(.flag($0)) })
    }
}

/// Inspection only: historical input ports are explicitly distinct from current wiring.
/// Every nested call remains separate; never guess one Map item from a node UUID.
struct WorkflowConnectionSnapshot: Identifiable {
    var id: String { runID.uuidString + ":" + stepID.uuidString }
    let runID: UUID
    let revision: UUID
    let stepID: UUID
    let address: [WorkflowAddressComponent]
    let operationID: String
    let value: WorkflowValue
    let run: WorkflowRun
    let call: WorkflowPlanCallRecord
}
enum WorkflowConnectionPresentation {
    @MainActor static func title(_ connection: WorkflowConnection, graph: WorkflowGraph?, registry: WorkflowRegistry, tools: [WorkflowToolDefinition], language: UILanguageStore?, disambiguateNodeNames: Bool = true) -> String {
        func endpoint(_ id: UUID, _ port: String, input: Bool) -> String {
            guard let node = graph?.nodes.first(where: { $0.id == id }) else { return metadataText(language, "unavailableNode") }
            let definition = registry.definition(for: node, tools: tools)
            let portName = (input ? definition?.inputs : definition?.outputs)?.first(where: { $0.id == port })?.title ?? port
            // Canvas geometry changes must not sort every same-name node per wire.
            // The inspector retains the full collection's disambiguated aliases.
            let nodeName = disambiguateNodeNames
                ? WorkflowHumanPresentation.name(node, in: graph?.nodes ?? [node], language: language)
                : (node.title.isEmpty ? definition.map { WorkflowCanvasPresentation.operationTitle($0, language: language) } ?? node.operationID : node.title)
            return nodeName + " · " + WorkflowCanvasPresentation.portTitle(operationID: node.operationID,
                portID: port, fallback: portName, input: input, language: language)
        }
        return endpoint(connection.sourceNode, connection.sourcePort, input: false) + " → " + endpoint(connection.targetNode, connection.targetPort, input: true)
    }
    static func snapshots(_ connection: WorkflowConnection, graphID: UUID, runs: [WorkflowRun]) -> [WorkflowConnectionSnapshot] {
        runs.flatMap { run in
            let records = run.planCheckpoint?.records ?? run.steps.map {
                WorkflowPlanCallRecord(address: .init(runID: run.id, path: [.node($0.node.id)]), step: $0)
            }
            return records.compactMap { call -> WorkflowConnectionSnapshot? in
                let owner: WorkflowPlan?
                if let checkpoint = run.planCheckpoint {
                    owner = owningPlan(path: call.address.path, in: checkpoint.plan)
                    guard call.address.runID == run.id, owner?.graphID == graphID else { return nil }
                } else {
                    guard run.graph.id == graphID else { return nil }
                    owner = nil
                }
                guard call.step.node.id == connection.targetNode,
                      let value = call.step.inputs[connection.targetPort] else { return nil }
                return WorkflowConnectionSnapshot(runID: run.id, revision: owner?.graphRevision ?? run.graph.revision,
                    stepID: call.step.id, address: call.address.path,
                    operationID: call.step.node.operationID, value: value, run: run, call: call)
            }
        }
    }
    private static func owningPlan(path: [WorkflowAddressComponent], in root: WorkflowPlan) -> WorkflowPlan? {
        var plan = root, offset = 0
        while offset < path.count {
            guard case .node(let id) = path[offset], let step = plan.steps.first(where: { $0.id == id }) else { return nil }
            if offset == path.count - 1 { return plan }
            switch (step.kind, path[offset + 1]) {
            case let (.branch(_, yes, no), .branch(selected)): plan = selected ? yes : no
            case let (.map(body, _), .item): plan = body
            case let (.loop(body, _, _, _), .iteration): plan = body
            case let (.invoke(reference, body), .tool(selected)) where reference == selected: plan = body
            default: return nil
            }
            offset += 2
        }
        return nil
    }
    static func configuredValue(source: WorkflowNode?) -> WorkflowValue? {
        guard let source else { return nil }
        if source.operationID == "d.value.input", let value = source.dataConfiguration?.value { return .data(value) }
        if source.operationID == "d.asset.reference", let reference = source.assetReference { return .asset(reference) }
        return nil
    }
}
private struct WorkflowConnectionInspection: View {
    let controller: WorkflowController
    let connection: WorkflowConnection
    @Environment(\.dLanguageStore) private var language
    var body: some View {
        DisclosureGroup(workflowText(language, "workflow.connection.inspect")) {
            if let value = WorkflowConnectionPresentation.configuredValue(source: controller.graph?.nodes.first {
                $0.id == connection.sourceNode
            }) {
                WorkflowStepValues(title: workflowText(language, "workflow.connection.configured"),
                    values: [connection.targetPort: value], operationID: "", portsAreInputs: true,
                    controller: controller, onReturnText: { _ in }, allowsReturn: false)
            }
            let snapshots = WorkflowConnectionPresentation.snapshots(connection, graphID: controller.graph?.id ?? UUID(), runs: controller.history(for: connection.targetNode))
            Text(workflowText(language, "workflow.connection.history"))
                .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
            if snapshots.isEmpty {
                Text(workflowText(language, "workflow.connection.noData"))
                    .workbenchSheetFont(WorkbenchDesign.Font.caption)
            }
            ForEach(snapshots.reversed()) { snapshot in
                DisclosureGroup(WorkflowHumanPresentation.run(snapshot.run, in: controller.runs, stages: controller.batchStages, language: language) + " · " + WorkflowHumanPresentation.call(snapshot.call, in: WorkflowWorkspacePanels.records(in: snapshot.run), language: language)) {
                    WorkflowTechnicalDetails(value: snapshot.runID.uuidString + "\n" + snapshot.stepID.uuidString + "\n" + snapshot.revision.uuidString + "\n" + String(describing: snapshot.address))
                    WorkflowStepValues(title: snapshot.call.step.node.title, values: [connection.targetPort: snapshot.value],
                        operationID: snapshot.operationID, portsAreInputs: true, controller: controller,
                        onReturnText: { _ in }, allowsReturn: false)
                }
            }
        }.accessibilityIdentifier("workflow-connection-inspect-" + connection.id.uuidString)
    }
}

private struct WorkflowCanvasConnectionInspector: View {
    let controller: WorkflowController
    let connection: WorkflowConnection
    let onClose: () -> Void
    @Environment(\.dLanguageStore) private var language

    var body: some View {
        WorkbenchScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button(workflowText(language, "baseline02.ui.label.back"), systemImage: "chevron.left") { onClose() }
                    Text(workflowText(language, "canvas.connection.title", fallback: "连接"))
                        .font(.title3.weight(.semibold))
                    Spacer()
                }
                if let source = controller.graph?.nodes.first(where: { $0.id == connection.sourceNode }),
                   let target = controller.graph?.nodes.first(where: { $0.id == connection.targetNode }) {
                    let sourceDefinition = controller.registry.definition(for: source, tools: controller.tools)
                    let targetDefinition = controller.registry.definition(for: target, tools: controller.tools)
                    let sourceName = WorkflowNodeIdentity.resolve(node: source, definition: sourceDefinition,
                        modelChoices: controller.modelChoices, assets: controller.availableAssets,
                        tools: controller.tools, language: language).title
                    let targetName = WorkflowNodeIdentity.resolve(node: target, definition: targetDefinition,
                        modelChoices: controller.modelChoices, assets: controller.availableAssets,
                        tools: controller.tools, language: language).title
                    let sourceTitle = WorkflowCanvasPresentation.portTitle(operationID: source.operationID, portID: connection.sourcePort, fallback: sourceDefinition?.outputs.first(where: { $0.id == connection.sourcePort })?.title ?? connection.sourcePort, input: false, language: language)
                    Text(sourceName + " · " + sourceTitle)
                    Image(systemName: "arrow.down").foregroundStyle(.workbenchDetail)
                    Text(targetName + " · " + WorkflowCanvasPresentation.portTitle(operationID: target.operationID, portID: connection.targetPort, fallback: targetDefinition?.inputs.first(where: { $0.id == connection.targetPort })?.title ?? connection.targetPort, input: true, language: language))
                    if let port = sourceDefinition?.outputs.first(where: { $0.id == connection.sourcePort }) {
                        Text(WorkflowCanvasPresentation.portDetail(port, language: language))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                    }
                    if let step = controller.latestStep(for: source.id),
                       let value = step.outputs[connection.sourcePort] {
                        Text(controller.presentationStatus(for: source.id).map {
                            $0.comparison == .matching ? workflowText(language, "canvas.connection.saved")
                                : WorkflowOutputComparisonText.title($0.comparison, language: language)
                        } ?? workflowText(language, "canvas.connection.saved"))
                            .workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        WorkflowStepValues(title: sourceTitle,
                            values: [connection.sourcePort: value], operationID: source.operationID,
                            portsAreInputs: false, controller: controller,
                            onReturnText: { _ in }, allowsReturn: false)
                    } else {
                        Text(workflowText(language, "canvas.connection.notRun", fallback: "未运行：没有已保存的来源输出"))
                            .foregroundStyle(.workbenchDetail)
                    }
                }
                Button(workflowText(language, "workflow.action.disconnect"),
                       systemImage: "link.badge.minus", role: .destructive) {
                    controller.disconnect(connection.id)
                    onClose()
                }
                .disabled(!controller.canEditCanvas)
                .accessibilityIdentifier("canvas-disconnect-" + connection.id.uuidString)
                WorkflowConnectionInspection(controller: controller, connection: connection)
            }.padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 16).frame(maxWidth: .infinity, alignment: .leading)
        }
        .workbenchPanel(cornerRadius: 12)
        .accessibilityIdentifier("canvas-connection-inspector")
    }
}

private struct WorkflowStepValues: View {
    let title: String
    let values: [String: WorkflowValue]
    let operationID: String
    let portsAreInputs: Bool
    let controller: WorkflowController
    let onReturnText: (WorkflowAssetReference) -> Void
    let allowsReturn: Bool
    var metadata: SharedLibraryStore? = nil
    var resultScope: SharedLibraryQueryScope? = nil
    var displayTitles: [String: String] = [:]
    var scopeDescription: String? = nil
    @State private var resultQuery = WorkflowResultQueryState()
    @State private var annotationRequest: AssetAnnotationRequest?
    private var references: [WorkflowAssetReference] {
        var seen = Set<WorkflowAssetReference>()
        return values.keys.sorted().flatMap { values[$0].map(savedAssets) ?? [] }.filter { seen.insert($0).inserted }
    }
    private var resultIdentity: WorkflowResultQueryState.Identity { .init(controller: controller, references: references) }
    private func matches(_ reference: WorkflowAssetReference) -> Bool { portsAreInputs || resultQuery.matches(reference, store: metadata) }
    private func visible(_ value: WorkflowValue) -> Bool {
        portsAreInputs || resultQuery.keepsVisible(value, store: metadata)
    }
    @Environment(\.dLanguageStore) private var languageStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold))
            if !portsAreInputs, let metadata, !references.isEmpty {
                WorkflowResultQueryControls(state: resultQuery, store: metadata, scope: resultScope, scopeDescription: scopeDescription).workbenchHelp("RESULT-FILTER")
            }
            if values.isEmpty {
                Text(workflowText(languageStore, "workflow.value.none"))
                    .foregroundStyle(.workbenchDetail)
            }
            ForEach(values.keys.sorted(), id: \.self) { port in
                if let value = values[port], visible(value) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(displayTitles[port] ?? WorkflowCanvasPresentation.portTitle(
                            operationID: operationID,
                            portID: port,
                            fallback: port,
                            input: portsAreInputs,
                            language: languageStore
                        )).workbenchSheetFont(WorkbenchDesign.Font.caption).foregroundStyle(.workbenchDetail)
                        switch value {
                        case .asset(let reference):
                            WorkflowAssetPreview(controller: controller, reference: reference)
                            WorkflowAssetIdentity(reference: reference)
                            if reference.kind == .text && allowsReturn {
                                Button(workflowText(languageStore, "workflow.action.returnToText"),
                                       systemImage: "arrowshape.turn.up.backward") {
                                    onReturnText(reference)
                                }
                            }
                        case .collection(let candidates):
                            ForEach(candidates.filter { $0.asset.map(matches) ?? true }) { candidate in
                                WorkflowCandidatePreview(controller: controller, candidate: candidate,
                                                         selected: false, onSelect: nil)
                            }
                        case .data(let value):
                            WorkflowDatumSnapshotView(value: value)
                        case .receipt(let receipt):
                            Text(receipt.names.joined(separator: "、"))
                            WorkflowTechnicalDetails(value: receipt.hashes.joined(separator: "\n"))
                        }
                        ForEach(savedAssets(value).filter(matches), id: \.self) { reference in
                            WorkflowAssetOrganization(controller: controller, reference: reference, metadata: metadata,
                                onQuery: portsAreInputs ? nil : { properties in resultQuery.query.properties = .merging(resultQuery.query.properties, properties) },
                                onEdit: { request in var captured = request; captured.context = scopeDescription; annotationRequest = captured })
                        }
                    }
                    .padding(8)
                    .foregroundStyle(.workbenchPrimary)
                    .background(.workbenchBlock, in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
        .task(id: resultIdentity) {
            guard !portsAreInputs, metadata != nil, !references.isEmpty else { return }
            await resultQuery.load(identity: resultIdentity) { try await controller.services.store.libraryMetadataSnapshots() }
        }
        .onDisappear { resultQuery.invalidate() }
        .workbenchSheet(item: $annotationRequest, title: workflowText(languageStore, "childPanel.name.metadata"), size: .form) { request in
            AssetAnnotationEditor(snapshot: request.snapshot, context: request.context, validate: request.validate, save: request.save) { annotationRequest = nil }
        }
    }
    private func savedAssets(_ value: WorkflowValue) -> [WorkflowAssetReference] {
        WorkflowResultQueryState.references(in: value)
    }

}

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
    private(set) var failure: WorkflowIssue?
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
                                catch { controller.reportIssue(error as? WorkflowIssue ?? WorkflowIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed")) }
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
                    Label(ChatErrorText.display(error, code: candidate.errorCode, arguments: candidate.errorArguments ?? [:], language: languageStore), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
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
                    throw WorkflowIssue(workflowText(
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

private struct WorkflowInspectorSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    @Environment(\.chatDisplayPreferences) private var preferences
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) {
            Text(title).font(.system(size: WorkbenchDesign.Font.caption, weight: .semibold))
                .padding(.leading, WorkbenchDesign.Space.labelInset).padding(.top, WorkbenchDesign.Space.compactInset)
            VStack(alignment: .leading, spacing: WorkbenchDesign.Space.compactInset) { content }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, WorkbenchDesign.Space.contentInset).padding(.vertical, WorkbenchDesign.Space.block)
                .background(preferences.resolvedAppearance.palette(for: scheme).ink(WorkbenchDesign.Ink.block),
                            in: RoundedRectangle(cornerRadius: WorkbenchDesign.Radius.block, style: .continuous))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct WorkflowMetadataRow: View {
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

private struct WorkflowAssetIdentity: View {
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

@MainActor private struct WorkflowStarters: View {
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

private enum WorkflowExampleChoice: String, CaseIterable, Identifiable {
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

struct WorkflowPendingConnection: Equatable {
    let nodeID: UUID
    let port: String
    var input: Bool = false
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

    @MainActor static func choiceTitle(fieldID: String, value: String, language: UILanguageStore?) -> String {
        if ["thinking", "preserveThinking", "reasoningEffort"].contains(fieldID),
           ["model", "on", "off", "low", "medium", "high", "xhigh"].contains(value) {
            return workflowText(language, "chat.configurationValue." + value)
        }
        if fieldID == "memoryStrategySelection" {
            return workflowText(language, value == "automatic" ? "memory.automatic" : "memory.fixed")
        }
        guard fieldID == "loadingStrategy" else { return value }
        if value == "automatic" { return workflowText(language, "memory.automatic") }
        if value == "resident" { return workflowText(language, "memory.resident") }
        if value == "ssdLayered" { return workflowText(language, "memory.layered") }
        guard value == "staged" else { return value }
        return workflowText(language, "workflow.loading.staged")
    }

    @MainActor static func fieldTitle(
        operationID: String,
        field: WorkflowFieldDefinition,
        language: UILanguageStore?
    ) -> String {
        if ["loadingStrategy", "memoryStrategySelection"].contains(field.id) { return workflowText(language, "memory.loading") }
        return workflowText(language, "workflow.operation.\(operationID).field.\(field.id)", fallback: field.title)
    }

    @MainActor static func fieldHelp(operationID: String, field: WorkflowFieldDefinition, language: UILanguageStore?) -> String? {
        guard field.id == "referenceAutoFit" || field.id == "thinkingBudgetTokens" else { return nil }
        return workflowText(language, "workflow.operation.\(operationID).field.\(field.id).help")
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

private extension WorkflowProgressMessage {
    var showsLowMemory: Bool { code == "phase.lowMemoryExecution" || code == "lowMemorySteps" }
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
