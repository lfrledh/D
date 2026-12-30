import AppKit
import CoreTransferable
import DWorkbench
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

private struct WorkflowPrepareNodeKey: EnvironmentKey {
    static let defaultValue: (@MainActor (UUID) -> Void)? = nil
}
private struct WorkflowPreparingModelsKey: EnvironmentKey { static let defaultValue: Set<String> = [] }
extension EnvironmentValues {
    var workflowPrepareNode: (@MainActor (UUID) -> Void)? {
        get { self[WorkflowPrepareNodeKey.self] }
        set { self[WorkflowPrepareNodeKey.self] = newValue }
    }
    var workflowPreparingModels: Set<String> {
        get { self[WorkflowPreparingModelsKey.self] }
        set { self[WorkflowPreparingModelsKey.self] = newValue }
    }
}

struct WorkflowGraphSurface: View {
    @Environment(\.workbenchBackground) private var localBackground
    @Environment(\.chatDisplayPreferences) private var displayPreferences
    @Environment(\.colorScheme) private var colorScheme
    private static let emptyGraph = WorkflowGraph()
    let controller: WorkflowController
    let graph: WorkflowGraph?
    var visibleOperationRect: CGRect? = nil
    var scrollLimitY: CGFloat? = nil
    @Binding var zoom: CGFloat
    @Binding var tool: WorkflowCanvasTool
    @State private var scrollPosition = ScrollPosition()
    @Binding var navigationRequest: WorkflowCanvasNavigationRequest?
    @Binding var viewportInteractionLocked: Bool
    let viewContext: WorkflowCanvasViewContext
    @Binding var pendingConnection: WorkflowPendingConnection?
    @Binding var selectedConnectionID: UUID?
    let readOnly: Bool
    var inspectedNodeID: UUID? = nil
    var runTargetNodeID: UUID? = nil
    var planMarks:[UUID:WorkflowPlanMark]=[:]
    let onPlan: (UUID, Bool) -> Void
    var onSetRunTarget: (UUID) -> Void = { _ in }
    var onPlanRange: ((UUID, Int) -> Void)? = nil
    var onViewResults: ((UUID) -> Void)? = nil
    var nodeSizeObserver: ((UUID, CGSize) -> Void)?
    var viewportSizeObserver: ((WorkflowCanvasViewportMeasurement) -> Void)?
    var portCenterObserver: (([WorkflowPortIdentity: CGPoint]) -> Void)?
    var onScrollObservation: (WorkflowCanvasViewContext, WorkflowCanvasScrollObservation) -> Void = { _, _ in }
    var onNavigationTakeover: () -> Void = {}
    var onDropItem: (WorkflowCanvasTransfer, CGPoint) -> Bool = { _, _ in false }
    var onDropCanvasFile: @MainActor (URL, CGPoint) async -> Bool = { _, _ in false }
    var onBindAsset: (UUID, UUID?, UUID, UUID) -> Bool = { _, _, _, _ in false }
    var onInspect: (UUID) -> Void = { _ in }
    var onChooseModel: (UUID) -> Void = { _ in }
    var editText: (UUID) -> Void = { _ in }
    var starters: (() -> AnyView)?
    var onClearSelection: () -> Void = {}
    var onRequestKeyboardFocus: () -> Void = {}
    var onQuickUse: ((WorkflowNode) -> Void)? = nil
    var onViewInternals: ((WorkflowToolReference) -> Void)? = nil
    var blankMenu: (() -> WorkbenchMenuRows)? = nil
    var selectionMenu: (() -> WorkbenchMenuRows)? = nil
    @Environment(\.dLanguageStore) private var languageStore
    @GestureState private var gestureScale: CGFloat = 1
    @State private var nodeDrag = WorkflowCanvasNodeDragPresentation()
    @State private var stableOrigin: WorkflowCanvasStableOrigin?
    @State private var retainedExtent: WorkflowCanvasRetainedExtent?
    @State private var pendingConnectionScope: WorkflowCanvasScope?
    @State private var connectionDrag = WorkflowConnectionDragPresentation()
    @State private var measuredPortCenters: [WorkflowPortIdentity: CGPoint] = [:]
    @State private var mismatch: WorkflowWireMismatch?
    @State private var connectionIssue: WorkflowCanvasConnectionIssue?
    @State private var handPointer = WorkflowCanvasPointerPresentation()
    @State private var scrollTracking = WorkflowCanvasScrollTracking()
    @State private var controlBounds: [CGRect] = []
    @State private var nodeControlBounds: [UUID: [CGRect]] = [:]
    @State private var clipViewportSize: CGSize?
    @State private var resizeAnchorRaw: CGPoint?
    @State private var cardSizes: [UUID: CGSize] = [:]
    @State private var marquee: WorkflowCanvasMarquee?
    @State private var libraryDropPreview = WorkflowLibraryDropPreview()
    @State private var libraryDropIssues = WorkflowLibraryDropIssues()
    @State private var refusedWebDrop = false

    var body: some View {
        #if DEBUG
        let _ = WorkflowCanvasUpdateProbe.surfaceBody?()
        #endif
        let graph = self.graph ?? Self.emptyGraph
        let inferred = controller.registry.inferredContainerKinds(in: graph, tools: controller.tools)
        let selectedIDs = Set(WorkflowObjectSelection.nodes(in: self.graph, single: controller.selectedNodeID,
            multiple: controller.selectedNodeIDs, connection: selectedConnectionID).map(\.id))
        let soleSelectedID = selectedIDs.count == 1 ? selectedIDs.first : nil
        Group {
                let scope = WorkflowCanvasScope(
                    rootGraphID: controller.rootGraph?.id ?? graph.id,
                    rootRevision: controller.rootGraph?.revision ?? graph.revision,
                    graphID: graph.id,
                    bodyPath: controller.bodyPath,
                    projectID: controller.projectID, instanceID: controller.projectInstanceID
                )
                let naturalGeometry = WorkflowGraphGeometry(
                    graph: graph, tools: controller.tools, registry: controller.registry
                )
                let retainedOrigin = stableOrigin?.identity == scope.identity
                    ? stableOrigin?.translation : nil
                let activeOrigin = nodeDrag.active?.scope == scope ? nodeDrag.active?.origin : nil
                let origin = WorkflowCanvasOriginPolicy.resolved(
                    natural: naturalGeometry.translation,
                    retained: retainedOrigin,
                    active: activeOrigin
                )
                let geometry = naturalGeometry.reframed(
                    translation: origin,
                    minimumSize: retainedExtent?.size(for: scope.identity, translation: origin) ?? .zero
                )
                GeometryReader { viewport in
                let viewportSize = clipViewportSize ?? viewport.size
                let layout = WorkflowCanvasViewportGeometry(
                    graphSize: geometry.size, viewportSize: viewportSize,
                    zoom: effectiveZoom, translation: geometry.translation
                )
                let renderZoom = effectiveZoom
                let operationRect = visibleOperationRect ?? CGRect(origin: .zero, size: viewport.size)
                let contentSize = layout.unscaledGraphSize
                let edge = layout.unscaledPadding
                ScrollView([.horizontal, .vertical]) {
                    ZStack(alignment: .topLeading) {
                        displayPreferences.resolvedAppearance.palette(for: colorScheme).canvasColor.opacity(localBackground == nil ? 1 : 0)
                            .overlay {
                                WorkflowCanvasDotGrid(zoom: renderZoom, color: displayPreferences.resolvedAppearance.palette(for: colorScheme).ink(WorkbenchDesign.Ink.grid))
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                            .contentShape(Rectangle())
                            .modifier(WorkflowHandPointerStyle(presentation: handPointer, tool: tool))
                            .help(graph.nodes.isEmpty || libraryDropPreview.location != nil
                                ? workflowText(languageStore, "workflow.canvas.dropHint") : "")
                            .background(viewportInput(geometry: geometry, layout: layout, scope: scope))
                            .background(WorkbenchCanvasScrollGeometry(area: operationRect, lowerEdge: scrollLimitY)
                                .allowsHitTesting(false).accessibilityHidden(true))
                            .workbenchContextMenu { if let blankMenu { blankMenu() } }
                        ZStack(alignment: .topLeading) {
                        ForEach(graph.nodes) { node in
                            let position = geometry.displayPosition(node.id)
                            WorkflowNodeCard(
                                controller: controller,
                                scale: effectiveZoom,
                                graph: graph,
                                scope: scope,
                                node: node,
                                definition: controller.registry.definition(for: node, tools: controller.tools, inferred: inferred),
                                pendingConnection: $pendingConnection,
                                tool: tool,
                                pointerPresentation: handPointer,
                                pendingConnectionScope: pendingConnectionScope,
                                readOnly: readOnly,
                                selected: selectedIDs.contains(node.id),
                                soleSelection: soleSelectedID == node.id,
                                inspecting: inspectedNodeID == node.id,
                                runTarget: runTargetNodeID == node.id,
                                onPlan: onPlan,
                                onSetRunTarget: onSetRunTarget,
                                onPlanRange: onPlanRange, onViewResults: onViewResults, onQuickUse: onQuickUse,
                                onBindAsset: onBindAsset,
                                onInspect: onInspect, onChooseModel: onChooseModel, editText: editText, onViewInternals: onViewInternals, selectionMenu: selectionMenu,
                                selectForMenu: {
                                    guard scope.isCurrent(in: controller) else { return }
                                    if !selectedIDs.contains(node.id) {
                                        controller.selectedNodeIDs = []
                                        controller.selectedNodeID = node.id
                                        selectedConnectionID = nil
                                    }
                                },
                                portVisible: { port, delta in
                                    guard let center = measuredPortCenters[port],
                                          let index = graph.nodes.firstIndex(where: { $0.id == node.id }) else { return false }
                                    let point = CGPoint(x: center.x + delta.x / renderZoom, y: center.y + delta.y / renderZoom)
                                    let frames = WorkflowConnectionGeometry.nodeFrames(geometry: geometry, sizes: cardSizes)
                                    return !graph.nodes.dropFirst(index + 1).contains { other in
                                        frames[other.id].map { WorkflowConnectionGeometry.nodePlate($0).cgPath.contains(point) } ?? false
                                    }
                                },
                                onSelectPort: { port in selectPort(port, scope: scope) },
                                onPortDrag: { port, delta in
                                    guard canConnect(in: scope), let center = measuredPortCenters[port] else { return }
                                    let pending = WorkflowPendingConnection(nodeID: port.nodeID, port: port.port, input: port.input)
                                    if pendingConnection != pending { pendingConnection = pending }
                                    if pendingConnectionScope != scope { pendingConnectionScope = scope }
                                    connectionDrag.point = CGPoint(x: center.x + delta.width / renderZoom, y: center.y + delta.height / renderZoom)
                                    if !viewportInteractionLocked { viewportInteractionLocked = true }
                                    if connectionIssue != nil { connectionIssue = nil }
                                },
                                onPortDragEnd: { target in finishConnection(to: target, scope: scope) }
                            )
                            .overlay { if let mark=planMarks[node.id] { WorkflowPlanBadge(mark:mark,scale:renderZoom).frame(width: WorkflowCanvasLayoutPolicy.width(node.id, in: geometry.graph) * renderZoom) } }
                            .onGeometryChange(for: CGSize.self) { CGSize(width: $0.size.width / renderZoom - 22, height: $0.size.height / renderZoom) } action: { size in
                                cardSizes[node.id] = size
                                nodeSizeObserver?(node.id, size)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            // Keep the full intrinsic event bounds. A short outer frame
                            // would paint ports below it but reject their native hits.
                            .offset(x: (position.x - WorkflowCanvasLayoutPolicy.width(node.id, in: geometry.graph) / 2 - 11) * effectiveZoom,
                                    y: (position.y - WorkflowNodePortLayout.titleHeight / 2) * effectiveZoom)
                            .modifier(WorkflowNodeDragOffset(presentation: nodeDrag,
                                moving: nodeDrag.movingNodeIDs.contains(node.id), scale: effectiveZoom))
                        }
                        }
                        // Offset-positioned cards keep their intrinsic layout size.
                        // Anchor that stack at the graph origin; centering it would
                        // move the painted cards away from pointer/connection geometry.
                        .frame(width: geometry.size.width * effectiveZoom, height: geometry.size.height * effectiveZoom,
                               alignment: .topLeading)
                        // Main wires and their event receivers belong behind opaque node plates.
                        // Edge ports meet the main wires directly; node plates retain their z-order.
                        .backgroundPreferenceValue(WorkflowPortAnchorPreferenceKey.self) { anchors in
                        GeometryReader { proxy in
                            let centers = anchors.mapValues { CGPoint(x: proxy[$0].x / effectiveZoom, y: proxy[$0].y / effectiveZoom) }
                            WorkflowConnectionLayer(
                                graph: graph,
                                registry: controller.registry,
                                tools: controller.tools,
                                geometry: geometry,
                                dragPresentation: nodeDrag,
                                portCenters: centers,
                                controlBounds: controlBounds,
                                cardSizes: cardSizes,
                                selectedConnectionID: selectedConnectionID,
                                pendingConnection: pendingConnection,
                                dragPoint: connectionDrag,
                                canDisconnect: !readOnly && controller.canEditCanvas,
                                onSelect: { connectionID in
                                    if scope.isCurrent(in: controller) {
                                        controller.selectedNodeID = nil; controller.selectedNodeIDs = []
                                        selectedConnectionID = connectionID
                                    }
                                },
                                onDisconnect: { connection in
                                    guard !readOnly, WorkflowCanvasConnectionEditing.disconnect(connection,
                                        scope: scope, controller: controller) else { return }
                                    if selectedConnectionID == connection.id { selectedConnectionID = nil }
                                }
                            )
                            .scaleEffect(effectiveZoom, anchor: .topLeading)
                            .onAppear { updatePortCenters(centers) }
                            .onChange(of: centers) { _, updated in updatePortCenters(updated) }
                        }
                    }
                    .overlayPreferenceValue(WorkflowNodeControlPreferenceKey.self) { anchors in
                        GeometryReader { proxy in
                            let frames = anchors.map { proxy[$0.anchor].applying(CGAffineTransform(scaleX: 1/effectiveZoom, y: 1/effectiveZoom)) }
                            let owned = Dictionary(grouping: anchors.filter { $0.nodeID != nil }, by: { $0.nodeID! })
                                .mapValues { $0.map { proxy[$0.anchor].applying(CGAffineTransform(scaleX: 1/effectiveZoom, y: 1/effectiveZoom)) } }
                            Color.clear.allowsHitTesting(false)
                                .onAppear { updateControlBounds(frames); nodeControlBounds = owned; nodeDrag.latestOwnedControlBounds = owned }
                                .onChange(of: frames) { _, next in
                                    updateControlBounds(next)
                                    nodeDrag.latestOwnedControlBounds = owned
                                    if nodeDrag.active == nil { nodeControlBounds = owned }
                                }
                                .onChange(of: owned) { _, next in
                                    nodeDrag.latestOwnedControlBounds = next
                                    if nodeDrag.active == nil { nodeControlBounds = next }
                                }
                        }.allowsHitTesting(false)
                    }
                    .offset(x: edge.width * effectiveZoom, y: edge.height * effectiveZoom)
                    if let marquee, marquee.scope == scope {
                        Rectangle()
                            .fill(Color.accentColor.opacity(0.13))
                            .frame(width: marquee.rect.width * effectiveZoom, height: marquee.rect.height * effectiveZoom)
                            .position(x: marquee.rect.midX * effectiveZoom, y: marquee.rect.midY * effectiveZoom)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    }
                    .frame(width: (contentSize.width + edge.width * 2) * effectiveZoom,
                           height: (contentSize.height + edge.height * 2) * effectiveZoom)
                    .coordinateSpace(name: WorkflowCanvasCoordinateSpace.name)
                    .contentShape(Rectangle())
                    .background {
                        QuickFilePromiseDrop(enabled: !readOnly && controller.canEditCanvas,
                            hover: { _ in controller.canEditCanvas && controller.readOnlyReason == nil },
                            leave: { libraryDropPreview.clear() },
                            receive: { reads, location in
                                let point = CGPoint(x: location.x / renderZoom - edge.width, y: location.y / renderZoom - edge.height)
                                let destination = WorkflowLibraryDropTarget.hit(point, graph: graph, geometry: geometry,
                                    centers: measuredPortCenters, sizes: cardSizes)
                                return receiveCanvasImages(reads, at: geometry.rawPoint(forDisplayPoint: point),
                                    destination: destination, scope: scope)
                            }, failure: { error in
                                reportImageDrop(error, scope: scope, token: libraryDropIssues.begin(scope: scope))
                            })
                    }
                    .mediaDrop(delegate: WorkflowLibrarySurfaceDrop(preview: libraryDropPreview, scope: scope,
                        makeHit: {
                            libraryDropIssues.begin(scope: scope)
                            let map = WorkflowLibraryDropHitMap(graph: graph, geometry: geometry, centers: measuredPortCenters, sizes: cardSizes)
                            return { point in map.hit(CGPoint(x: point.x / renderZoom - edge.width, y: point.y / renderZoom - edge.height)) }
                        },
                        assess: { value, port in WorkflowLibraryPortDrop.admission(value, port: port,
                            scope: scope, controller: controller) }) { providers, location in
                        guard providers.count == 1, let provider = providers.first,
                              !readOnly, let target = controller.canvasInsertionTarget(),
                              let issueToken = libraryDropIssues.token(for: scope) else { return false }
                        let raw = geometry.rawPoint(forDisplayPoint: CGPoint(
                            x: location.x / renderZoom - edge.width, y: location.y / renderZoom - edge.height))
                        let destination = WorkflowLibraryDropTarget.hit(CGPoint(x: location.x / renderZoom - edge.width,
                            y: location.y / renderZoom - edge.height), graph: graph, geometry: geometry,
                            centers: measuredPortCenters, sizes: cardSizes)
                        let custom = provider.hasItemConformingToTypeIdentifier(UTType.workflowCanvasItem.identifier)
                        if !custom {
                            do {
                                if let reads = try QuickDropFileRead.beginImages(providers) {
                                    return receiveCanvasImages(reads, at: raw, destination: destination, scope: scope)
                                }
                            } catch {
                                reportImageDrop(error, scope: scope, token: issueToken)
                                return true
                            }
                        }
                        let origin = WorkflowNodeDragOrigin.current, dropZoom = renderZoom
                        let read = WorkflowCanvasTransfer.beginDataRead(provider, type: custom ? .workflowCanvasItem : .fileURL)
                        Task { @MainActor in
                            do {
                                let bytes = try await WorkflowCanvasTransfer.consumeDataRead(read)
                                guard controller.isCurrent(target) else { throw DIssue("Drop target changed.", code: "container.stale") }
                                if custom {
                                    let value = try WorkflowCanvasTransfer.decode(bytes)
                                    if value.libraryPayload != nil, case .port(let port) = destination {
                                        _ = WorkflowLibraryPortDrop.submit(value, port: port, scope: scope, controller: controller, language: languageStore) { message in
                                            libraryDropIssues.report(message.reason, code: message.code, arguments: message.arguments ?? [:], scope: scope, token: issueToken)
                                        }
                                    } else {
                                        if value.libraryPayload != nil, destination == .blocked { throw DIssue("Drop target does not accept this source.", code: "container.dropTarget") }
                                        let insertion = origin?.insertionPoint(raw, bytes: bytes, value: value, zoom: dropZoom) ?? raw
                                        _ = acceptSurfaceDrop([value], at: insertion, scope: scope)
                                    }
                                }
                                else if let url = URL(dataRepresentation: bytes, relativeTo: nil), url.isFileURL {
                                    guard destination == .canvas else { throw DIssue("Drop target does not accept this source.", code: "container.dropTarget") }
                                    _ = await acceptFileDrop([url], at: raw, scope: scope)
                                } else { throw CocoaError(.fileReadUnsupportedScheme) }
                            } catch {
                                guard !Task.isCancelled, controller.isCurrent(target) else { return }
                                let issue = DIssue(presenting: error, fallbackCode: "container.issue.actionFailed")
                                controller.reportIssue(issue)
                                libraryDropIssues.report(issue.reason, code: issue.code, arguments: issue.arguments ?? [:], scope: scope, token: issueToken)
                            }
                        }
                        return true
                    }, viewportRefusal: $refusedWebDrop)
                    .overlay(alignment: .topLeading) { WorkflowLibraryDropFeedback(preview: libraryDropPreview) }
                    .onChange(of: scope) { _, _ in libraryDropPreview.clear() }
                    .onChange(of: scope.identity) { _, _ in libraryDropIssues.clear() }
                    .onChange(of: renderZoom) { _, _ in libraryDropPreview.clear() }
                    .onChange(of: edge) { _, _ in libraryDropPreview.clear() }
                    .onDisappear { libraryDropPreview.clear(); libraryDropIssues.clear() }
                    .frame(width: layout.contentSize.width,
                           height: layout.contentSize.height,
                           alignment: .topLeading)
                }
                .accessibilityIdentifier("workflow-graph-surface")
                .overlayPreferenceValue(WorkflowLiveStepAnchor.self) { steps in
                    GeometryReader { proxy in
                        ForEach(steps) { step in
                            let bounds = proxy[step.bounds]
                            let center = WorkflowLiveStepAnchor.center(for: bounds, in: operationRect)
                            WorkflowStatusBadge(status: step.status, comparison: .matching, scale: step.scale)
                                .fixedSize().position(center)
                                .accessibilityIdentifier("workflow-active-step-status-" + step.id.uuidString)
                        }
                    }
                    .allowsHitTesting(false)
                }
                .overlayPreferenceValue(WorkflowNodeToolbarAnchor.self) { toolbar in
                    GeometryReader { proxy in
                        dropOverlays(toolbar, in: proxy, area: operationRect, scope: scope)
                    }
                }
                .scrollIndicators(.never)
                .scrollPosition($scrollPosition)
                .onScrollGeometryChange(for: WorkflowCanvasScrollObservation.self) { scroll in
                    let size = clipViewportSize ?? scroll.containerSize
                    return WorkflowCanvasScrollObservation(contentOffset: scroll.contentOffset,
                        containerSize: size, zoom: effectiveZoom,
                        visibleRawCenter: WorkflowCanvasViewportGeometry(graphSize: geometry.size,
                            viewportSize: size, zoom: effectiveZoom,
                            translation: geometry.translation).visibleRawCenter(offset: scroll.contentOffset),
                        contentSize: scroll.contentSize)
                } action: { _, observation in
                    scrollTracking.offset = observation.contentOffset
                    if navigationRequest == nil, scope.isCurrent(in: controller), !scrollTracking.isPanning {
                        onScrollObservation(viewContext, observation)
                    }
                }

                .onAppear {
                    retainedExtent = .init(identity: scope.identity, translation: geometry.translation, size: geometry.size)
                }
                .onChange(of: navigationRequest) { _, request in
                    if request != nil { scrollTracking.wheelZoom.cancel() }
                }
                .onChange(of: clipViewportSize) { old, new in
                    guard let new, new.width > 0, new.height > 0 else { return }
                    guard navigationRequest == nil else { resizeAnchorRaw = nil; return }
                    scrollTracking.wheelZoom.cancel()
                    let previous = WorkflowCanvasViewportGeometry(graphSize: geometry.size,
                        viewportSize: old ?? viewport.size,
                        zoom: effectiveZoom, translation: geometry.translation)
                    let next = WorkflowCanvasViewportGeometry(graphSize: geometry.size,
                        viewportSize: new, zoom: effectiveZoom, translation: geometry.translation)
                    let raw = resizeAnchorRaw ?? (old == nil
                        ? navigationRequest?.rawCenter ?? naturalCenter(of: geometry.graph)
                        : previous.visibleRawCenter(offset: scrollTracking.offset))
                    resizeAnchorRaw = nil
                    scrollPosition.scrollTo(point: next.centeredOffset(on: raw))
                }
                .onChange(of: zoom) { old, new in
                    guard old != new, new == zoom, !viewportInteractionLocked, navigationRequest == nil else { return }
                    if scrollTracking.wheelZoom.consumeScaleChange(to: new) { return }
                    let previous = WorkflowCanvasViewportGeometry(graphSize: geometry.size,
                        viewportSize: viewportSize, zoom: old, translation: geometry.translation)
                    let next = WorkflowCanvasViewportGeometry(graphSize: geometry.size,
                        viewportSize: viewportSize, zoom: new, translation: geometry.translation)
                    let offset = next.centeredOffset(
                        on: previous.visibleRawCenter(offset: scrollTracking.offset))
                    scrollPosition.scrollTo(point: offset)
                }
                .simultaneousGesture(
                    MagnificationGesture()
                        .updating($gestureScale) { value, state, _ in state = value }
                        .onChanged { _ in scrollTracking.wheelZoom.cancel(); onNavigationTakeover() }
                        .onEnded { value in
                            if !viewportInteractionLocked {
                                zoom = WorkflowCanvasLayoutPolicy.clampedInteractiveZoom(zoom * value,
                                                                                         current: zoom)
                            }
                        }
                )
                .onChange(of: scope) { _, next in
                    scrollTracking.wheelZoom.cancel()
                    marquee = nil
                    viewportInteractionLocked = false
                    if nodeDrag.active?.scope != next { nodeDrag.invalidate(); viewportInteractionLocked = false }
                    if stableOrigin?.identity != next.identity { stableOrigin = nil }
                    if pendingConnectionScope != next {
                        pendingConnection = nil
                        pendingConnectionScope = nil
                        connectionDrag.point = nil
                        connectionIssue = nil
                    }
                }
                .onChange(of: tool) { _, next in
                    scrollTracking.wheelZoom.cancel()
                    marquee = nil
                    viewportInteractionLocked = false
                    if next == .hand {
                        pendingConnection = nil
                        pendingConnectionScope = nil
                        connectionDrag.point = nil
                        connectionIssue = nil
                    }
                }
                .onChange(of: WorkflowCanvasRetainedExtent(identity: scope.identity,
                    translation: geometry.translation, size: geometry.size)) { _, value in
                    retainedExtent = value
                }
                .onChange(of: graph.connections) { _, _ in connectionIssue = nil }
                .onChange(of: naturalGeometry.translation) { _, natural in
                    guard nodeDrag.active == nil,
                          let retained = stableOrigin,
                          retained.identity == scope.identity else { return }
                    let reachable = WorkflowCanvasOriginPolicy.resolved(
                        natural: natural,
                        retained: retained.translation,
                        active: nil
                    )
                    if reachable != retained.translation {
                        stableOrigin = WorkflowCanvasStableOrigin(
                            identity: retained.identity,
                            translation: reachable
                        )
                    }
                }
                .onChange(of: readOnly || !controller.canEditCanvas) { _, blocked in
                    if blocked {
                        nodeDrag.invalidate()
                        marquee = nil
                        clearConnection()
                    }
                }
                .onDisappear {
                    scrollTracking.wheelZoom.cancel()
                    nodeDrag.invalidate()
                    marquee = nil
                    clearConnection()
                    viewportInteractionLocked = false
                }
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 8) {
                        if let pendingConnection {
                            HStack(spacing: 8) {
                                Label(workflowText(
                                    languageStore,
                                    pendingConnection.input ? "workflow.connection.chooseOutput" : "workflow.connection.chooseInput",
                                    fallback: pendingConnection.input ? "已选择输入 {port}，请选择来源输出" : "已选择输出 {port}，请选择目标输入",
                                    arguments: ["port": pendingConnection.port]
                                ), systemImage: "link")
                                Button(workflowText(languageStore, "workflow.connection.cancel")) {
                                    clearConnection()
                                }
                                    .buttonStyle(WorkbenchGlassButtonStyle(compact: true))
                                .workflowNodeControl()
                            }
                            .workbenchSheetFont(WorkbenchDesign.Font.caption)
                            .padding(8)
                            .workbenchPanel(cornerRadius: 8)
                        }
                        if let connectionIssue {
                            connectionNotice(connectionIssue, scope: scope)
                        }
                    }
                    .padding(10)
                    .frame(width: operationRect.width, height: operationRect.height, alignment: .topLeading)
                    .position(x: operationRect.midX, y: operationRect.midY)
                }
                if refusedWebDrop {
                    // Keep the notice inside the visible work area, clear of the template chooser.
                    WebOnlyDropHint()
                        .frame(width: operationRect.width, height: operationRect.height)
                        .position(x: operationRect.midX, y: operationRect.midY)
                        .allowsHitTesting(false)
                } else if self.graph == nil || (self.graph?.nodes.isEmpty == true && !readOnly) {
                    if !readOnly, let starters {
                        starters()
                            .frame(width: operationRect.width, height: operationRect.height)
                            .position(x: operationRect.midX, y: operationRect.midY)
                    } else {
                    WorkflowEmptyCanvasMessage(title: workflowText(languageStore,
                        self.graph == nil ? "workflow.canvas.empty" : "workflow.canvas.noNodes"),
                        detail: workflowText(languageStore,
                            self.graph == nil ? "workflow.canvas.emptyDescription" : "workflow.canvas.addFirstNode"))
                        .frame(width: operationRect.width, height: operationRect.height)
                        .position(x: operationRect.midX, y: operationRect.midY)
                        .allowsHitTesting(false)
                    }
                }
                }
        }
    }

    private func updatePortCenters(_ centers: [WorkflowPortIdentity: CGPoint]) {
        nodeDrag.latestPortCenters = centers
        if nodeDrag.active == nil, measuredPortCenters != centers { measuredPortCenters = centers }
        portCenterObserver?(centers)
        if let pendingConnection, connectionDrag.point != nil,
           centers[WorkflowPortIdentity(nodeID: pendingConnection.nodeID,
               port: pendingConnection.port, input: pendingConnection.input)] == nil {
            clearConnection()
        }
    }

    private func updateControlBounds(_ frames: [CGRect]) {
        nodeDrag.latestControlBounds = frames
        if nodeDrag.active == nil, controlBounds != frames { controlBounds = frames }
    }

    private func restoreMeasuredHits() {
        measuredPortCenters = nodeDrag.latestPortCenters
        controlBounds = nodeDrag.latestControlBounds
        nodeControlBounds = nodeDrag.latestOwnedControlBounds
    }

    private func canConnect(in scope: WorkflowCanvasScope) -> Bool {
        tool == .pointer && !readOnly && controller.canEditCanvas
            && controller.readOnlyReason == nil && scope.isCurrent(in: controller)
    }

    private func clearConnection() {
        pendingConnection = nil; pendingConnectionScope = nil
        connectionDrag.point = nil; viewportInteractionLocked = false
    }

    private func selectPort(_ port: WorkflowPortIdentity, scope: WorkflowCanvasScope) {
        guard canConnect(in: scope) else { return }
        if let pendingConnection, pendingConnection.input != port.input, pendingConnectionScope == scope {
            finishConnection(to: port, scope: scope)
        } else {
            pendingConnection = WorkflowPendingConnection(nodeID: port.nodeID, port: port.port, input: port.input)
            pendingConnectionScope = scope; connectionIssue = nil
        }
    }

    private func connectionNotice(_ issue: WorkflowCanvasConnectionIssue, scope: WorkflowCanvasScope) -> some View {
        HStack {
            if issue == .incompatibleKind, let mismatch, mismatch.scope == scope {
                Text(mismatch.message(languageStore)).foregroundStyle(.orange)
                if let kind = mismatch.adjustment {
                    Button(workflowText(languageStore, "canvas.connection.accept", arguments: [
                        "kind": WorkflowCanvasPresentation.kind(kind, language: languageStore)
                    ])) {
                        guard canConnect(in: mismatch.scope) else { return }
                        controller.acceptContainerConnection(mismatch.edge, kind: kind)
                        connectionIssue = nil
                    }
                    .buttonStyle(WorkbenchGlassButtonStyle(compact: true))
                    .workflowNodeControl()
                }
            } else {
                Text(issue.message(language: languageStore)).foregroundStyle(.orange)
            }
        }
        .workbenchSheetFont(WorkbenchDesign.Font.caption)
        .padding(8).workbenchPanel(cornerRadius: 8)
    }

    private func finishConnection(to target: WorkflowPortIdentity?, scope: WorkflowCanvasScope) {
        let start = pendingConnection
        let current = pendingConnectionScope == scope && canConnect(in: scope)
        clearConnection()
        guard current, let start, let target, let graph = controller.graph,
              let ends = WorkflowCanvasConnectionPolicy.directedPorts(
                WorkflowPortIdentity(nodeID: start.nodeID, port: start.port, input: start.input), target) else { return }
        if let issue = WorkflowCanvasConnectionPolicy.issue(graph: graph, registry: controller.registry,
            tools: controller.tools, sourceNodeID: ends.output.nodeID, sourcePort: ends.output.port,
            targetNodeID: ends.input.nodeID, targetPort: ends.input.port) {
            mismatch = issue == .incompatibleKind ? WorkflowWireMismatch(
                graph: graph, registry: controller.registry, tools: controller.tools, scope: scope,
                edge: .init(sourceNode: ends.output.nodeID, sourcePort: ends.output.port,
                            targetNode: ends.input.nodeID, targetPort: ends.input.port)) : nil
            connectionIssue = issue; return
        }
        controller.connect(source: ends.output.nodeID, sourcePort: ends.output.port,
                           target: ends.input.nodeID, targetPort: ends.input.port)
    }

    private func naturalCenter(of graph: WorkflowGraph) -> CGPoint {
        let geometry = WorkflowGraphGeometry(graph: graph, tools: controller.tools, registry: controller.registry)
        return CGPoint(x: geometry.size.width / 2 - geometry.translation.width,
                       y: geometry.size.height / 2 - geometry.translation.height)
    }

    private var effectiveZoom: CGFloat {
        viewportInteractionLocked ? zoom : WorkflowCanvasLayoutPolicy.clampedInteractiveZoom(
            zoom * gestureScale, current: zoom)
    }

    private func viewportInput(geometry: WorkflowGraphGeometry, layout: WorkflowCanvasViewportGeometry,
                               scope: WorkflowCanvasScope)
        -> WorkflowCanvasViewportInput {
        WorkflowCanvasViewportInput(
            tool: tool,
            onHandPressedChanged: { handPointer.pressed = $0 },
            onNodePressedChanged: { handPointer.pressedNode = $0 },
            onRequestKeyboardFocus: onRequestKeyboardFocus,
            interactionScope: scope,
            wheelZoom: scrollTracking.wheelZoom,
            navigationID: navigationRequest?.id,
            navigationCenter: navigationRequest.map { $0.rawCenter ?? naturalCenter(of: geometry.graph) },
            onNavigationReached: { id, offset, size in
                guard navigationRequest?.id == id, scope.isCurrent(in: controller) else { return }
                let current = WorkflowCanvasViewportGeometry(graphSize: geometry.size, viewportSize: size,
                    zoom: zoom, translation: geometry.translation)
                scrollTracking.offset = offset
                if clipViewportSize != size {
                    // Publish the dimensions and restored anchor together. A queued
                    // first measurement must not later replace this with graph center.
                    resizeAnchorRaw = current.visibleRawCenter(offset: offset)
                    clipViewportSize = size
                }
                onScrollObservation(viewContext, WorkflowCanvasScrollObservation(contentOffset: offset,
                    containerSize: size, zoom: zoom, visibleRawCenter: current.visibleRawCenter(offset: offset),
                    contentSize: current.contentSize))
                navigationRequest = nil
            },
            onNavigationTakeover: onNavigationTakeover,
            wheelLayout: { size in
                WorkflowCanvasViewportGeometry(graphSize: geometry.size, viewportSize: size,
                    zoom: effectiveZoom, translation: geometry.translation)
            },
            pointerTarget: { point, offset, _ in
                // Match the layout actually drawn, including the interval between a
                // native clip resize and delivery of its SwiftUI measurement.
                let raw = layout.rawPoint(screenPoint: point, offset: offset)
                let display = CGPoint(x: raw.x + geometry.translation.width,
                                      y: raw.y + geometry.translation.height)
                // Resolve the topmost card before testing wires or controls belonging to
                // covered cards. This matches the drawing stack and avoids invisible hits.
                for node in geometry.graph.nodes.reversed() {
                    let center = geometry.displayPosition(node.id)
                    let size = cardSizes[node.id] ?? CGSize(width: WorkflowCanvasLayoutPolicy.width(node.id, in: geometry.graph), height: 600)
                    let frame = CGRect(x: center.x - size.width / 2, y: center.y - WorkflowNodePortLayout.titleHeight / 2,
                                       width: size.width, height: size.height)
                    if WorkflowConnectionGeometry.nodePlate(frame).cgPath.contains(display) {
                        if nodeControlBounds[node.id]?.contains(where: { $0.contains(display) }) == true { return .control }
                        if tool == .pointer, measuredPortCenters.contains(where: {
                            $0.key.nodeID == node.id && WorkflowNodePortLayout.containsHit(delta: CGPoint(x: display.x - $0.value.x, y: display.y - $0.value.y), collapsed: geometry.graph.layout.first(where: { $0.nodeID == node.id })?.collapsed == true)
                        }) { return .control }
                        if WorkflowAssetContainer.isContainer(node.operationID),
                           geometry.graph.layout.first(where: { $0.nodeID == node.id })?.collapsed != true,
                           display.y >= center.y + WorkflowNodePortLayout.titleHeight / 2 + WorkbenchDesign.Space.inset {
                            return .containerBody(node.id)
                        }
                        return .node(node.id)
                    }
                }
                if geometry.graph.connections.contains(where: {
                    WorkflowConnectionGeometry.hitPath(for: $0, geometry: geometry,
                        portCenters: measuredPortCenters, excluding: controlBounds,
                        nodeFrames: WorkflowConnectionGeometry.nodeFrames(geometry: geometry, sizes: cardSizes))
                        .cgPath.contains(display)
                }) { return .control }
                return .blank
            },
            onPointer: { update in
                guard scope.isCurrent(in: controller) else { return }
                switch update.target {
                case .control: break
                case .node(let id), .containerBody(let id):
                    switch update.phase {
                    case .began:
                        beginDrag(sessionID: update.sessionID, nodeID: id,
                            originalPosition: geometry.rawPosition(id), translation: update.translation,
                            scope: scope, origin: geometry.translation)
                    case .changed:
                        updateDrag(sessionID: update.sessionID, nodeID: id,
                            translation: update.translation, scope: scope)
                    case .ended:
                        finishDrag(sessionID: update.sessionID, nodeID: id,
                            translation: update.translation, scope: scope)
                    case .cancelled:
                        nodeDrag.cancel(sessionID: update.sessionID); restoreMeasuredHits(); viewportInteractionLocked = false
                    case .clicked:
                        onInspect(id)
                    }
                case .blank:
                    let start = CGPoint(x: (update.startPoint.x + update.startOffset.x) / zoom,
                                        y: (update.startPoint.y + update.startOffset.y) / zoom)
                    let current = CGPoint(x: start.x + update.translation.width / zoom,
                                          y: start.y + update.translation.height / zoom)
                    switch update.phase {
                    case .began:
                        marquee = WorkflowCanvasMarquee(scope: scope, start: start, current: current,
                            baseline: update.extendingSelection ? controller.selectedNodeIDs : [])
                        viewportInteractionLocked = true
                    case .changed: marquee?.current = current
                    case .ended:
                        marquee?.current = current
                        if let marquee {
                            controller.selectedNodeIDs = marquee.selectedIDs(geometry: geometry,
                                cardSizes: cardSizes, edge: layout.unscaledPadding,
                                registry: controller.registry, tools: controller.tools)
                        }
                        controller.selectedNodeID = nil; selectedConnectionID = nil
                        marquee = nil; viewportInteractionLocked = false
                    case .cancelled: marquee = nil; viewportInteractionLocked = false
                    case .clicked:
                        controller.selectedNodeID = nil; controller.selectedNodeIDs = []
                        selectedConnectionID = nil
                        onClearSelection()
                    }
                }
            },
            onPan: { [capturedZoom = zoom] active, offset, size in
                scrollTracking.isPanning = active
                viewportInteractionLocked = active
                scrollTracking.offset = offset
                if !active {
                    let layout = WorkflowCanvasViewportGeometry(graphSize: geometry.size,
                        viewportSize: size, zoom: capturedZoom, translation: geometry.translation)
                    onScrollObservation(viewContext, WorkflowCanvasScrollObservation(contentOffset: offset,
                        containerSize: size, zoom: capturedZoom, isGestureEnd: true,
                        visibleRawCenter: layout.visibleRawCenter(offset: offset)))
                }
            },
            navigationAllowed: {
                WorkflowCanvasViewportNavigationGate.allows(
                    marqueeActive: marquee != nil,
                    interactionLocked: viewportInteractionLocked,
                    nodeDragging: nodeDrag.active != nil,
                    outputDragging: connectionDrag.point != nil)
            },
            allowsEvent: { point, offset, size in
                let current = WorkflowCanvasViewportGeometry(graphSize: geometry.size,
                    viewportSize: size, zoom: zoom, translation: geometry.translation)
                let raw = current.rawPoint(screenPoint: point,
                    offset: scrollTracking.wheelZoom.offset(in: current, scope: scope) ?? offset)
                for node in geometry.graph.nodes {
                    let center = geometry.rawPosition(node.id)
                    let height = cardSizes[node.id]?.height ?? 600
                    if abs(raw.x - center.x) <= WorkflowCanvasLayoutPolicy.width(node.id, in: geometry.graph) / 2,
                       raw.y >= center.y - WorkflowNodePortLayout.titleHeight / 2,
                       raw.y <= center.y - WorkflowNodePortLayout.titleHeight / 2 + height { return false }
                }
                return true
            },
            onViewportSize: { measured in
                let size = measured.clip
                let raw = clipViewportSize.map { oldSize in
                    WorkflowCanvasViewportGeometry(graphSize: geometry.size,
                        viewportSize: oldSize, zoom: zoom,
                        translation: geometry.translation).visibleRawCenter(offset: scrollTracking.offset)
                }
                let capturedNavigationID = navigationRequest?.id
                Task { @MainActor in
                    guard scope.isCurrent(in: controller) else { return }
                    if clipViewportSize != size {
                        resizeAnchorRaw = navigationRequest?.id == capturedNavigationID ? raw : nil
                        clipViewportSize = size
                    }
                    viewportSizeObserver?(measured)
                }
            },
            onWheel: { delta, point, offset, size in
                let old = WorkflowCanvasViewportGeometry(graphSize: geometry.size,
                    viewportSize: size, zoom: zoom, translation: geometry.translation)
                zoom = scrollTracking.wheelZoom.request(delta: delta * (displayPreferences.canvasNavigation?.resolvedSpeed ?? 1), mouse: point,
                    nativeOffset: offset, layout: old, scope: scope)
            })
    }

    private func beginDrag(
        sessionID: UUID,
        nodeID: UUID,
        originalPosition: CGPoint,
        translation: CGSize,
        scope: WorkflowCanvasScope,
        origin: CGSize
    ) {
        guard !readOnly, controller.canEditCanvas, controller.readOnlyReason == nil else {
            nodeDrag.invalidate()
            return
        }
        guard let graph = controller.graph,
              let target = controller.canvasInsertionTarget(),
              scope.isCurrent(in: controller) else { return }
        let selected: Set<UUID> = controller.selectedNodeIDs.contains(nodeID)
            ? controller.selectedNodeIDs : [nodeID]
        if !controller.selectedNodeIDs.contains(nodeID) {
            controller.selectedNodeIDs = [nodeID]
            controller.selectedNodeID = nodeID
        }
        let natural = WorkflowGraphGeometry(graph: graph, tools: controller.tools,
                                            registry: controller.registry)
        let positions = Dictionary(uniqueKeysWithValues: graph.nodes
            .filter { selected.contains($0.id) }
            .map { ($0.id, natural.rawPosition($0.id)) })
        let layouts = Dictionary(uniqueKeysWithValues: graph.nodes
            .filter { selected.contains($0.id) }
            .map { node in
                (node.id, graph.layout.first(where: { $0.nodeID == node.id })
                    ?? WorkflowLayout(nodeID: node.id,
                        x: Double(natural.rawPosition(node.id).x),
                        y: Double(natural.rawPosition(node.id).y)))
            })
        let began = nodeDrag.begin(
            WorkflowCanvasNodeDragState(
                sessionID: sessionID,
                scope: scope,
                nodeID: nodeID,
                originalPosition: originalPosition,
                origin: origin,
                originalPositions: positions,
                originalLayouts: layouts,
                target: target
            ),
            screenTranslation: translation,
            zoom: effectiveZoom
        )
        if began {
            stableOrigin = WorkflowCanvasStableOrigin(identity: scope.identity, translation: origin)
            viewportInteractionLocked = true
        }
    }

    private func updateDrag(
        sessionID: UUID,
        nodeID: UUID,
        translation: CGSize,
        scope: WorkflowCanvasScope
    ) {
        guard !readOnly, controller.canEditCanvas, controller.readOnlyReason == nil else {
            nodeDrag.invalidate()
            return
        }
        _ = nodeDrag.update(
            sessionID: sessionID,
            nodeID: nodeID,
            scope: scope,
            screenTranslation: translation,
            zoom: effectiveZoom
        )
    }

    private func finishDrag(
        sessionID: UUID,
        nodeID: UUID,
        translation: CGSize,
        scope: WorkflowCanvasScope
    ) {
        defer { restoreMeasuredHits() }
        viewportInteractionLocked = false
        guard let drag = nodeDrag.finish(
            sessionID: sessionID,
            nodeID: nodeID,
            scope: scope,
            screenTranslation: translation,
            zoom: effectiveZoom
        ) else { return }
        let currentGraph = controller.graph
        let currentScope = currentGraph.map {
            WorkflowCanvasScope(
                rootGraphID: controller.rootGraph?.id ?? $0.id,
                rootRevision: controller.rootGraph?.revision ?? $0.revision,
                graphID: $0.id,
                bodyPath: controller.bodyPath,
                projectID: controller.projectID, instanceID: controller.projectInstanceID
            )
        }
        guard currentScope == scope,
              drag.canCommit(
                currentScope: currentScope,
                graph: currentGraph,
                currentPosition: currentGraph.map {
                    WorkflowGraphGeometry(
                        graph: $0, tools: controller.tools, registry: controller.registry
                    ).rawPosition(nodeID)
                },
                readOnly: readOnly || controller.readOnlyReason != nil,
                isRunning: controller.isRunning && !controller.canEditCanvas
              ),
              let target = drag.target,
              controller.isCurrent(target),
              let currentGraph else { return }
        let currentGeometry = WorkflowGraphGeometry(graph: currentGraph, tools: controller.tools,
                                                    registry: controller.registry)
        guard drag.originalPositions.allSatisfy({ id, point in
            currentGraph.nodes.contains(where: { $0.id == id })
                && currentGeometry.rawPosition(id) == point
        }) else { return }
        stableOrigin = WorkflowCanvasStableOrigin(identity: scope.identity, translation: drag.origin)
        let layouts = drag.previewPositions.compactMap { id, point -> WorkflowLayout? in
            guard var layout = drag.originalLayouts[id] else { return nil }
            layout.x = Double(point.x)
            layout.y = Double(point.y)
            return layout
        }
        guard layouts.count == drag.originalPositions.count else { return }
        controller.moveNodes(layouts, target: target)
    }

    private func dropOverlays(_ toolbar: WorkflowNodeToolbarAnchor.Payload?, in proxy: GeometryProxy,
                              area: CGRect, scope: WorkflowCanvasScope) -> some View {
        // A zoom lays the cards out once before its anchored scroll offset lands, so
        // the plate can leave the area for one pass. Hide the toolbar for that pass
        // instead of tearing down its controls and glass and building them again.
        let onscreen = toolbar.map { area.intersects(proxy[$0.bounds]) } ?? false
        let origin: CGPoint? = {
            guard let toolbar, nodeDrag.movingNodeIDs.isEmpty, !handPointer.pressed,
                  !scrollTracking.isPanning, marquee == nil else { return nil }
            let plate = proxy[toolbar.bounds]
            let below = plate.maxY + WorkbenchDesign.Space.gap
            let top = below + WorkbenchDesign.Height.bar <= area.maxY - WorkbenchDesign.Workflow.toolbarBottomReserve
                ? below : plate.minY - WorkbenchDesign.Workflow.actionClearance
            return CGPoint(x: plate.minX, y: top)
        }()
        return WorkflowDropOverlayLayout(area: area, toolbarOrigin: origin, avoidsToolbar: onscreen) {
            if origin != nil, let toolbar {
                toolbar.content.opacity(onscreen ? 1 : 0)
                    .allowsHitTesting(onscreen).accessibilityHidden(!onscreen)
            }
            if let issue = libraryDropIssues.issue, issue.isVisible(in: scope) {
                WorkflowLibraryDropIssueView(message: issue.message, code: issue.code, arguments: issue.arguments) { libraryDropIssues.clear() }
            }
        }
    }

    private func reportImageDrop(_ error: Error, scope: WorkflowCanvasScope, token: UUID) {
        guard libraryDropIssues.token(for: scope) == token else { return }
        let issue = DIssue(presenting: error, fallbackCode: "viewer.imageUnreadable")
        controller.reportIssue(issue)
        libraryDropIssues.report(issue.reason, code: issue.code, arguments: issue.arguments ?? [:], scope: scope, token: token)
    }

    private func receiveCanvasImages(_ reads: [QuickDropFileRead], at raw: CGPoint,
                                     destination: WorkflowLibraryDropTarget, scope: WorkflowCanvasScope) -> Bool {
        guard !readOnly, controller.canEditCanvas, let target = controller.canvasInsertionTarget() else { return false }
        let token = libraryDropIssues.begin(scope: scope)
        guard destination == .canvas, reads.count == 1, reads.first?.count == 1 else {
            reportImageDrop(DIssue("Drop a single image on blank canvas.", code: "container.dropTarget"),
                            scope: scope, token: token)
            return true
        }
        Task { @MainActor in
            do {
                let files = try await QuickDropFileRead.consume(reads) {
                    controller.isCurrent(target)
                }
                defer { withExtendedLifetime(files) {} }
                guard !Task.isCancelled, controller.isCurrent(target) else { return }
                _ = await acceptFileDrop(files.map(\.url), at: raw, scope: scope)
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled, controller.isCurrent(target) else { return }
                reportImageDrop(error, scope: scope, token: token)
            }
        }
        return true
    }

    func acceptFileDrop(_ urls: [URL], at rawPoint: CGPoint, scope: WorkflowCanvasScope) async -> Bool {
        guard urls.count == 1, let url = urls.first, url.isFileURL,
              !readOnly, controller.canEditCanvas, controller.readOnlyReason == nil,
              controller.graph == nil || scope.isCurrent(in: controller) else { return false }
        if intersectsNode(rawPoint) {
            controller.reportIssue(DIssue("Drop target changed", code: "container.dropTarget"))
            return true
        }
        return await onDropCanvasFile(url, rawPoint)
    }
    private func intersectsNode(_ rawPoint: CGPoint) -> Bool {
        guard let graph = self.graph else { return false }
        let geometry = WorkflowGraphGeometry(graph: graph, tools: controller.tools, registry: controller.registry)
        let point = CGPoint(x: rawPoint.x + geometry.translation.width, y: rawPoint.y + geometry.translation.height)
        return WorkflowConnectionGeometry.nodeFrames(geometry: geometry, sizes: cardSizes).values.contains {
            WorkflowConnectionGeometry.nodePlate($0).cgPath.contains(point)
        }
    }
    func acceptSurfaceDrop(
        _ items: [WorkflowCanvasTransfer],
        at rawPoint: CGPoint,
        scope: WorkflowCanvasScope
    ) -> Bool {
        guard items.count == 1, !readOnly, controller.canEditCanvas,
              controller.readOnlyReason == nil,
              let item = try? items[0].validated() else { return false }
        if controller.graph == nil {
            switch item {
            case .operation, .asset, .assetInstance, .tool, .library, .libraryItems: return onDropItem(item, rawPoint)
            case .output: return false
            }
        }
        guard scope.isCurrent(in: controller) else { return false }
        if item.libraryPayload != nil {
            if intersectsNode(rawPoint) {
                controller.reportIssue(DIssue("Drop target changed", code: "container.dropTarget"))
                return true
            }
        }
        switch item {
        case .operation, .asset, .assetInstance, .tool, .library, .libraryItems:
            return onDropItem(item, rawPoint)
        case .output:
            return false
        }
    }
}

private enum WorkflowCanvasCoordinateSpace {
    static let name = "workflow-canvas-unscaled"
}

@MainActor
enum WorkflowCanvasConnectionEditing {
    @discardableResult
    static func disconnect(_ connection: WorkflowConnection, scope: WorkflowCanvasScope,
                           controller: WorkflowController) -> Bool {
        guard scope.isCurrent(in: controller), controller.canEditCanvas,
              controller.graph?.connections.contains(connection) == true else { return false }
        controller.disconnect(connection.id)
        return true
    }
}

enum WorkflowCanvasConnectionSubmission {
    @discardableResult
    static func submit(tool: WorkflowCanvasTool, _ action: () -> Void) -> Bool {
        guard tool == .pointer else { return false }
        action()
        return true
    }
}

struct WorkflowCanvasMarquee {
    let scope: WorkflowCanvasScope
    let start: CGPoint
    var current: CGPoint
    let baseline: Set<UUID>

    var rect: CGRect {
        CGRect(x: min(start.x, current.x), y: min(start.y, current.y),
               width: abs(current.x - start.x), height: abs(current.y - start.y))
    }

    func selectedIDs(geometry: WorkflowGraphGeometry,
                     cardSizes: [UUID: CGSize], edge: CGSize,
                     registry: WorkflowRegistry = .standard,
                     tools: [WorkflowToolDefinition] = []) -> Set<UUID> {
        var selected = baseline
        for node in geometry.graph.nodes {
            let center = geometry.displayPosition(node.id)
            let definition = registry.definition(for: node, tools: tools)
            let fallbackHeight = geometry.graph.layout.first(where: { $0.nodeID == node.id })?.collapsed == true
                ? WorkflowNodePortLayout.portBottom(inputs: definition?.inputs.count ?? 0, outputs: definition?.outputs.count ?? 0, collapsed: true) : CGFloat(WorkflowLayout.cardHeightBudget(
                    inputs: definition?.inputs.count ?? 1, outputs: definition?.outputs.count ?? 1))
            let height = cardSizes[node.id]?.height ?? fallbackHeight
            let card = CGRect(x: center.x + edge.width - WorkflowCanvasLayoutPolicy.width(node.id, in: geometry.graph) / 2,
                              y: center.y + edge.height - WorkflowNodePortLayout.titleHeight / 2,
                              width: WorkflowCanvasLayoutPolicy.width(node.id, in: geometry.graph), height: height)
            if rect.intersects(card) { selected.insert(node.id) }
        }
        return selected
    }
}

private struct WorkflowConnectionLayer: View {
    @Environment(\.dLanguageStore) private var language
    let graph: WorkflowGraph
    let registry: WorkflowRegistry
    let tools: [WorkflowToolDefinition]
    let geometry: WorkflowGraphGeometry
    let dragPresentation: WorkflowCanvasNodeDragPresentation
    let portCenters: [WorkflowPortIdentity: CGPoint]
    let controlBounds: [CGRect]
    let cardSizes: [UUID: CGSize]
    let selectedConnectionID: UUID?
    let pendingConnection: WorkflowPendingConnection?
    let dragPoint: WorkflowConnectionDragPresentation
    let canDisconnect: Bool
    let onSelect: (UUID) -> Void
    let onDisconnect: (WorkflowConnection) -> Void

    var body: some View {
        let centers = WorkflowConnectionGeometry.movingFallbackCenters(
            graph: graph, geometry: geometry, measured: portCenters,
            moving: dragPresentation.movingNodeIDs, offset: dragPresentation.offset)
        let frames = WorkflowConnectionGeometry.nodeFrames(geometry: geometry, sizes: cardSizes,
            moving: dragPresentation.movingNodeIDs, offset: dragPresentation.offset)
        let paths = graph.connections.map {
            WorkflowConnectionGeometry.path(for: $0, geometry: geometry, portCenters: centers, nodeFrames: frames)
        }
        let drawingBounds = WorkflowConnectionGeometry.drawingBounds(size: geometry.size, paths: paths)
        let drawingOrigin = drawingBounds.origin
        ZStack(alignment: .topLeading) {
            WorkflowConnectionDrawing(strokes: zip(graph.connections, paths).map { connection, path in
                .init(path: path, color: WorkflowPortStyle.color(for: sourcePort(connection)),
                      selected: connection.id == selectedConnectionID)
            }, origin: drawingOrigin)
            // Preserve the full curve coordinate range, but allocate/draw only
            // the visible native child; distant nodes do not create a giant bitmap.
            .frame(width: drawingBounds.width, height: drawingBounds.height)
            .offset(x: drawingOrigin.x, y: drawingOrigin.y)
            .allowsHitTesting(false)

            // The captured node gesture owns the mouse until release/cancel.
            // Rebuild precise native wire hits once afterwards, not for every preview.
            if dragPresentation.movingNodeIDs.isEmpty {
                ForEach(graph.connections) { connection in
                    WorkflowConnectionInteraction(connection: connection, geometry: geometry,
                        portCenters: centers, controlBounds: controlBounds, nodeFrames: frames, canDisconnect: canDisconnect,
                        label: WorkflowConnectionPresentation.title(connection, graph: graph,
                            registry: registry, tools: tools, language: language, disambiguateNodeNames: false),
                        onSelect: { onSelect(connection.id) }, onDisconnect: { onDisconnect(connection) })
                }
            }
            WorkflowPendingConnectionLayer(pending: pendingConnection, drag: dragPoint,
                centers: centers, nodeFrames: frames, color: WorkflowPortStyle.color(for: pendingConnection.flatMap { sourcePort($0) }))

        }
        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
    }

    private func sourcePort(_ connection: WorkflowConnection) -> WorkflowPortDefinition? {
        sourcePort(WorkflowPendingConnection(nodeID: connection.sourceNode, port: connection.sourcePort))
    }

    private func sourcePort(_ source: WorkflowPendingConnection) -> WorkflowPortDefinition? {
        guard let node = graph.nodes.first(where: { $0.id == source.nodeID }) else { return nil }
        let definition = registry.definition(for: node, tools: tools)
        return (source.input ? definition?.inputs : definition?.outputs)?.first(where: { $0.id == source.port })
    }
}

@MainActor @Observable
final class WorkflowConnectionDragPresentation {
    var point: CGPoint?
}

private struct WorkflowPendingConnectionLayer: View {
    let pending: WorkflowPendingConnection?
    let drag: WorkflowConnectionDragPresentation
    let centers: [WorkflowPortIdentity: CGPoint]
    let nodeFrames: [UUID: CGRect]
    let color: Color
    var body: some View {
        if let pending, let point = drag.point,
           let dot = centers[.init(nodeID: pending.nodeID, port: pending.port, input: pending.input)] {
            let start = dot
            WorkflowConnectionGeometry.curve(from: pending.input ? point : start,
                to: pending.input ? start : point)
                .stroke(color, style: StrokeStyle(lineWidth: WorkbenchDesign.Stroke.selection, lineCap: .round)).allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

/// The hover affordance and menu share the same guarded, single-shot edit.
private struct WorkflowConnectionInteraction: View {
    @Environment(\.dLanguageStore) private var language
    let connection: WorkflowConnection
    let geometry: WorkflowGraphGeometry
    let portCenters: [WorkflowPortIdentity: CGPoint]
    let controlBounds: [CGRect]
    let nodeFrames: [UUID: CGRect]
    let canDisconnect: Bool
    let label: String
    let onSelect: () -> Void
    let onDisconnect: () -> Void
    @State private var hitCache = WorkflowConnectionHitCache()
    var body: some View {
        let hit = hitCache.path(for: connection,
            geometry: geometry, portCenters: portCenters, excluding: controlBounds, nodeFrames: nodeFrames)
        let ends = WorkflowConnectionGeometry.endpoints(for: connection,
            geometry: geometry, portCenters: portCenters, nodeFrames: nodeFrames)
        let middle = CGPoint(x: (ends.start.x + ends.end.x) / 2, y: (ends.start.y + ends.end.y) / 2)
        // AppKit also exports the representable's frame to accessibility. Keep
        // the host itself local to the stroke and cut button, in canvas points.
        let cut = WorkflowConnectionGeometry.canShowCut(at: middle,
            portCenters: Array(portCenters.values), controls: controlBounds + Array(nodeFrames.values))
        let bounds = hit.boundingRect.union(CGRect(x: middle.x - 13, y: middle.y - 13, width: 26, height: 26)).integral
        let local = hit.applying(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
        WorkflowConnectionReceiver(path: local.cgPath,
            midpoint: CGPoint(x: middle.x - bounds.minX, y: middle.y - bounds.minY),
            canDisconnect: canDisconnect, cutAvailable: cut, label: label,
            disconnectTitle: workflowText(language, "workflow.connection.disconnect", fallback: "断开连接"),
            identifier: "workflow-connection-" + connection.id.uuidString,
            onSelect: onSelect, onDisconnect: onDisconnect)
            .frame(width: bounds.width, height: bounds.height)
            .offset(x: bounds.minX, y: bounds.minY)
    }
}

private struct WorkflowNodeInspectButtonStyle: ButtonStyle {
    let inspecting: Bool
    var scale: CGFloat = 1

    func makeBody(configuration: Configuration) -> some View {
        let shape = WorkbenchControlShape.rounded(5 * scale)
        return configuration.label
            .frame(width: 22 * scale, height: 22 * scale)
            .foregroundStyle(inspecting || configuration.isPressed ? Color.accentColor : Color.primary)
            .background {
                shape
                    .fill(Color.accentColor.opacity(configuration.isPressed ? 0.32 : inspecting ? 0.16 : 0))
            }
            .background { Color.clear.workbenchPanel(in: shape) }
            .modifier(WorkbenchButtonFeedback(shape: shape, isPressed: configuration.isPressed,
                ink: .accentColor, pressedOpacity: 0))
    }
}

enum WorkflowNodePortLayout {
    static let titleHeight: CGFloat = WorkbenchDesign.Workflow.nodeTitleHeight
    static func rowHeight(collapsed: Bool) -> CGFloat { WorkbenchDesign.Workflow.portRowHeight }
    static func hitHeight(collapsed: Bool) -> CGFloat { collapsed ? 16 : 22 }
    static func firstCenter(collapsed: Bool) -> CGFloat { WorkbenchDesign.Space.inset + titleHeight + WorkbenchDesign.Space.iconLabelGap + rowHeight(collapsed: collapsed) / 2 }
    static func portBottom(inputs: Int, outputs: Int, collapsed: Bool) -> CGFloat {
        (WorkbenchDesign.Space.inset + titleHeight + WorkbenchDesign.Space.iconLabelGap) + CGFloat(max(inputs, outputs)) * rowHeight(collapsed: collapsed) + WorkbenchDesign.Space.inset
    }
    static func containsHit(delta: CGPoint, collapsed: Bool) -> Bool {
        pow(delta.x / 11, 2) + pow(delta.y / (hitHeight(collapsed: collapsed) / 2), 2) <= 1
    }
}

private struct WorkflowEmptyCanvasParts: PreferenceKey {
    static var defaultValue: [Anchor<CGRect>] { [] }
    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value += nextValue()
    }
}

/// Keep the system symbol, text styles and wrapping. Center their union, since
/// ContentUnavailableView also reserves vertical space beyond its visible content.
private struct WorkflowEmptyCanvasMessage: View {
    let title: String
    let detail: String
    @State private var insetAdjustment: CGSize = .zero

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "point.3.connected.trianglepath.dotted")
                .anchorPreference(key: WorkflowEmptyCanvasParts.self, value: .bounds) { [$0] }
        } description: {
            Text(detail).anchorPreference(key: WorkflowEmptyCanvasParts.self, value: .bounds) { [$0] }
        }
        .fixedSize(horizontal: false, vertical: true)
        .backgroundPreferenceValue(WorkflowEmptyCanvasParts.self) { parts in
            GeometryReader { proxy in
                if parts.count == 2 {
                    let bounds = proxy[parts[0]].union(proxy[parts[1]])
                    let adjustment = CGSize(width: proxy.size.width / 2 - bounds.midX,
                                            height: proxy.size.height / 2 - bounds.midY)
                    Color.clear.onChange(of: adjustment, initial: true) { _, value in insetAdjustment = value }
                }
            }.accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("workflow-canvas-empty")
        .offset(x: insetAdjustment.width, y: insetAdjustment.height)
    }
}

/// A repeated vector tile follows the scroll document without allocating a graph-sized bitmap.
private struct WorkflowCanvasDotGrid: View {
    let zoom: CGFloat
    let color: Color

    var body: some View {
        let tile = CGSize(width: WorkbenchDesign.Workflow.gridPitch * zoom, height: WorkbenchDesign.Workflow.gridPitch * zoom)
        Image(size: tile) { context in
            let dot = CGRect(x: WorkbenchDesign.Workflow.gridDotOrigin * zoom, y: WorkbenchDesign.Workflow.gridDotOrigin * zoom, width: zoom, height: zoom)
            context.fill(Path(ellipseIn: dot), with: .color(color))
        }
        .resizable(resizingMode: .tile)
    }
}

struct WorkflowLiveStepAnchor: PreferenceKey {
    struct Step: Identifiable {
        let id: UUID
        let status: WorkflowStepStatus
        let scale: CGFloat
        let bounds: Anchor<CGRect>
    }

    static var defaultValue: [Step] { [] }

    static func reduce(value: inout [Step], nextValue: () -> [Step]) {
        value.append(contentsOf: nextValue())
    }

    static func center(for badge: CGRect, in visible: CGRect) -> CGPoint {
        let area = visible.insetBy(dx: 8, dy: 8)
        return CGPoint(x: min(max(badge.midX, area.minX + badge.width / 2), area.maxX - badge.width / 2),
                       y: min(max(badge.midY, area.minY + badge.height / 2), area.maxY - badge.height / 2))
    }
}

private struct WorkflowNodeDragOffset: ViewModifier {
    let presentation: WorkflowCanvasNodeDragPresentation
    let moving: Bool
    var scale: CGFloat = 1
    func body(content: Content) -> some View {
        content.offset(moving ? CGSize(width: presentation.offset.width * scale, height: presentation.offset.height * scale) : .zero)
    }
}

struct WorkflowCanvasNodeDragCoordinator: Equatable {
    private(set) var active: WorkflowCanvasNodeDragState?

    @discardableResult
    mutating func begin(
        _ state: WorkflowCanvasNodeDragState,
        screenTranslation: CGSize,
        zoom: CGFloat
    ) -> Bool {
        guard active == nil else { return false }
        var state = state
        state.update(screenTranslation: screenTranslation, zoom: zoom)
        active = state
        return true
    }

    @discardableResult
    mutating func update(
        sessionID: UUID,
        nodeID: UUID,
        scope: WorkflowCanvasScope,
        screenTranslation: CGSize,
        zoom: CGFloat
    ) -> Bool {
        guard var state = active,
              state.sessionID == sessionID,
              state.nodeID == nodeID,
              state.scope == scope else { return false }
        state.update(screenTranslation: screenTranslation, zoom: zoom)
        active = state
        return true
    }

    mutating func finish(
        sessionID: UUID,
        nodeID: UUID,
        scope: WorkflowCanvasScope,
        screenTranslation: CGSize,
        zoom: CGFloat
    ) -> WorkflowCanvasNodeDragState? {
        guard update(
            sessionID: sessionID,
            nodeID: nodeID,
            scope: scope,
            screenTranslation: screenTranslation,
            zoom: zoom
        ) else { return nil }
        defer { active = nil }
        return active
    }

    mutating func cancel(sessionID: UUID) {
        if active?.sessionID == sessionID { active = nil }
    }

    mutating func invalidate() {
        active = nil
    }
}

enum WorkflowCanvasDragGeometry {
    static func rawPosition(original: CGPoint, screenTranslation: CGSize, zoom: CGFloat) -> CGPoint {
        guard zoom.isFinite, zoom > 0 else { return original }
        let position = CGPoint(
            x: original.x + screenTranslation.width / zoom,
            y: original.y + screenTranslation.height / zoom
        )
        guard position.x.isFinite, position.y.isFinite else { return original }
        return position
    }
}

struct WorkflowPortIdentity: Hashable {
    let nodeID: UUID
    let port: String
    let input: Bool
}

private struct WorkflowNodeControlAnchor { let nodeID: UUID?; let anchor: Anchor<CGRect> }
private struct WorkflowNodeControlPreferenceKey: PreferenceKey {
    static let defaultValue: [WorkflowNodeControlAnchor] = []
    static func reduce(value: inout [WorkflowNodeControlAnchor], nextValue: () -> [WorkflowNodeControlAnchor]) {
        value += nextValue()
    }
}

extension View {
    func workflowNodeControl(_ nodeID: UUID? = nil) -> some View {
        anchorPreference(key: WorkflowNodeControlPreferenceKey.self, value: .bounds) { [.init(nodeID: nodeID, anchor: $0)] }
    }
}

private struct WorkflowContainerControlRegion: ViewModifier {
    let nodeID: UUID?
    func body(content: Content) -> some View {
        if let nodeID { content.workflowNodeControl(nodeID) } else { content }
    }
}

extension WorkflowNodeDragOrigin {
    @MainActor func insertionPoint(_ point: CGPoint, bytes: Data, value: WorkflowCanvasTransfer, zoom: CGFloat) -> CGPoint {
        guard data == bytes, zoom > 0 else { return point }
        let width: CGFloat
        switch value {
        case .operation(let id, _): width = WorkflowAssetContainer.isContainer(id) ? CGFloat(WorkflowLayout.containerWidth(nil)) : WorkflowCanvasLayoutPolicy.nodeWidth
        case .tool: width = WorkflowCanvasLayoutPolicy.nodeWidth
        default: return point
        }
        return CGPoint(x: point.x - offset.x / zoom + width / 2,
                       y: point.y - offset.y / zoom + WorkflowNodePortLayout.titleHeight / 2)
    }
}
