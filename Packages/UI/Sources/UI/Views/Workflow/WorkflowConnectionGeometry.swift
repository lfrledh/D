import AppKit
import CoreTransferable
import DWorkbench
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct WorkflowPortAnchorPreferenceKey: PreferenceKey {
    static let defaultValue: [WorkflowPortIdentity: Anchor<CGPoint>] = [:]

    static func reduce(
        value: inout [WorkflowPortIdentity: Anchor<CGPoint>],
        nextValue: () -> [WorkflowPortIdentity: Anchor<CGPoint>]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

enum WorkflowConnectionGeometry {
    static func plateShape(scale: CGFloat = 1) -> WorkbenchControlShape {
        .rounded(WorkbenchDesign.Radius.panel * scale)
    }
    static func nodePlate(_ rect: CGRect) -> Path {
        plateShape().path(in: rect)
    }
    static func nodeFrames(geometry: WorkflowGraphGeometry, sizes: [UUID: CGSize],
                           moving: Set<UUID> = [], offset: CGSize = .zero) -> [UUID: CGRect] {
        Dictionary(uniqueKeysWithValues: geometry.graph.nodes.map { node in
            let center = geometry.displayPosition(node.id)
            let size = sizes[node.id] ?? CGSize(width: WorkflowCanvasLayoutPolicy.width(node.id, in: geometry.graph), height: geometry.estimatedHeights[node.id] ?? 180)
            return (node.id, CGRect(x: center.x - size.width / 2 + (moving.contains(node.id) ? offset.width : 0),
                y: center.y - WorkflowNodePortLayout.titleHeight / 2 + (moving.contains(node.id) ? offset.height : 0),
                width: size.width, height: size.height))
        })
    }
    static func edgePoint(_ point: CGPoint, input: Bool, frame: CGRect?) -> CGPoint {
        guard let frame else { return point }
        return CGPoint(x: input ? frame.minX : frame.maxX, y: point.y)
    }

    static func drawingBounds(size: CGSize, paths: [Path]) -> CGRect {
        paths.reduce(CGRect(origin: .zero, size: size)) { bounds, path in
            bounds.union(path.boundingRect.insetBy(dx: -3, dy: -3))
        }
    }

    static func canShowCut(at point: CGPoint, portCenters: [CGPoint], controls: [CGRect]) -> Bool {
        // A crowded midpoint must not cover another affordance. Its wire still has a menu.
        !portCenters.contains { hypot(point.x - $0.x, point.y - $0.y) <= 23 }
            && !controls.contains { $0.insetBy(dx: -11, dy: -11).contains(point) }
    }

    static func hitPath(
        for connection: WorkflowConnection,
        geometry: WorkflowGraphGeometry,
        portCenters: [WorkflowPortIdentity: CGPoint],
        excluding controls: [CGRect] = [],
        nodeFrames: [UUID: CGRect] = [:]
    ) -> Path {
        let ends = endpoints(for: connection, geometry: geometry, portCenters: portCenters, nodeFrames: nodeFrames)
        // Exclude the actual dot hit circles, rather than an arbitrary fraction
        // that either hides a short wire or steals a long wire's endpoint.
        var hit = path(for: connection, geometry: geometry, portCenters: portCenters, nodeFrames: nodeFrames)
            .strokedPath(StrokeStyle(lineWidth: 12, lineCap: .round))
        let bounds = hit.boundingRect
        for point in Array(portCenters.values) + (nodeFrames.isEmpty ? [ends.start, ends.end] : []) {
            let circle = CGRect(x: point.x - 12, y: point.y - 12, width: 24, height: 24)
            if bounds.intersects(circle) { hit = hit.subtracting(Path(ellipseIn: circle)) }
        }
        for rect in controls where bounds.intersects(rect) { hit = hit.subtracting(Path(rect)) }
        for rect in nodeFrames.values where bounds.intersects(rect) { hit = hit.subtracting(nodePlate(rect)) }
        return hit
    }

    /// Real anchors already include the card transform. Only collapsed/missing
    /// anchors need an explicit offset, otherwise connected dots move twice.
    static func movingFallbackCenters(graph: WorkflowGraph, geometry: WorkflowGraphGeometry,
                                      measured: [WorkflowPortIdentity: CGPoint],
                                      moving: Set<UUID>, offset: CGSize) -> [WorkflowPortIdentity: CGPoint] {
        guard !moving.isEmpty else { return measured }
        var centers = measured
        for connection in graph.connections {
            let ends = endpoints(for: connection, geometry: geometry, portCenters: measured)
            let source = WorkflowPortIdentity(nodeID: connection.sourceNode, port: connection.sourcePort, input: false)
            let target = WorkflowPortIdentity(nodeID: connection.targetNode, port: connection.targetPort, input: true)
            if centers[source] == nil, moving.contains(source.nodeID) {
                centers[source] = CGPoint(x: ends.start.x + offset.width, y: ends.start.y + offset.height)
            }
            if centers[target] == nil, moving.contains(target.nodeID) {
                centers[target] = CGPoint(x: ends.end.x + offset.width, y: ends.end.y + offset.height)
            }
        }
        return centers
    }

    static func endpoints(
        for connection: WorkflowConnection,
        geometry: WorkflowGraphGeometry,
        portCenters: [WorkflowPortIdentity: CGPoint],
        nodeFrames: [UUID: CGRect] = [:]
    ) -> (start: CGPoint, end: CGPoint) {
        let source = WorkflowPortIdentity(
            nodeID: connection.sourceNode, port: connection.sourcePort, input: false
        )
        let target = WorkflowPortIdentity(
            nodeID: connection.targetNode, port: connection.targetPort, input: true
        )
        let sourceCenter = geometry.displayPosition(connection.sourceNode)
        let targetCenter = geometry.displayPosition(connection.targetNode)
        return (
            portCenters[source] ?? CGPoint(x: nodeFrames[connection.sourceNode]?.maxX ?? sourceCenter.x + WorkflowCanvasLayoutPolicy.width(connection.sourceNode, in: geometry.graph) / 2, y: sourceCenter.y),
            portCenters[target] ?? CGPoint(x: nodeFrames[connection.targetNode]?.minX ?? targetCenter.x - WorkflowCanvasLayoutPolicy.width(connection.targetNode, in: geometry.graph) / 2, y: targetCenter.y)
        )
    }

    static func path(
        for connection: WorkflowConnection,
        geometry: WorkflowGraphGeometry,
        portCenters: [WorkflowPortIdentity: CGPoint],
        nodeFrames: [UUID: CGRect] = [:]
    ) -> Path {
        let points = endpoints(for: connection, geometry: geometry, portCenters: portCenters, nodeFrames: nodeFrames)
        return curve(from: points.start, to: points.end)
    }

    static func curve(from start: CGPoint, to end: CGPoint) -> Path {
        let horizontal = max(50, abs(end.x - start.x) * 0.45)
        var path = Path()
        path.move(to: start)
        path.addCurve(
            to: end,
            control1: CGPoint(x: start.x + horizontal, y: start.y),
            control2: CGPoint(x: end.x - horizontal, y: end.y)
        )
        return path
    }
}

enum WorkflowCanvasConnectionIssue: Equatable {
    case staleScope, sameNode, unknownPort, incompatibleKind, occupiedInput, duplicate, cycle

    @MainActor
    func message(language: UILanguageStore?) -> String {
        switch self {
        case .staleScope: workflowText(language, "canvas.connection.staleScope", fallback: "画布已变化，请重新拖动连接。")
        case .sameNode: workflowText(language, "canvas.connection.sameNode", fallback: "不能将节点连到自身。")
        case .unknownPort: workflowText(language, "canvas.connection.unknownPort", fallback: "端口或节点已变化。")
        case .incompatibleKind: workflowText(language, "canvas.connection.incompatible", fallback: "端口数据类型不兼容。")
        case .occupiedInput: workflowText(language, "canvas.connection.occupied", fallback: "输入端口已有连接，请先断开。")
        case .duplicate: workflowText(language, "canvas.connection.duplicate", fallback: "这条连接已存在。")
        case .cycle: workflowText(language, "canvas.connection.cycle", fallback: "该连接会形成无效循环。")
        }
    }
}

struct WorkflowWireMismatch {
    let scope: WorkflowCanvasScope
    let edge: WorkflowConnection
    let expected: [WorkflowDataKind]
    let supplied: [WorkflowDataKind]
    let manual: Bool
    let adjustment: WorkflowDataKind?

    init?(graph: WorkflowGraph, registry: WorkflowRegistry, tools: [WorkflowToolDefinition],
          scope: WorkflowCanvasScope, edge: WorkflowConnection) {
        var proposed = graph
        proposed.connections.append(edge)
        guard let conflict = WorkflowCanvasConnectionPolicy.conflict(proposed, registry, tools),
              let index = graph.nodes.firstIndex(where: { $0.id == conflict.0.targetNode }) else { return nil }
        let target = graph.nodes[index]
        self.scope = scope
        self.edge = edge
        expected = conflict.1
        supplied = conflict.2
        manual = WorkflowAssetContainer.hasSelectableInput(target.operationID)
            && target.parameters["kind"] != .text("auto")
        if conflict.0.id == edge.id, manual, supplied.count == 1, let kind = supplied.first, kind != .receipt {
            proposed.nodes[index].parameters["kind"] = .text(kind.rawValue)
            adjustment = (try? registry.validate(proposed, tools: tools)) != nil ? kind : nil
        } else {
            adjustment = nil
        }
    }

    @MainActor func message(_ language: UILanguageStore?) -> String {
        func label(_ kinds: [WorkflowDataKind]) -> String {
            kinds.map { kind in
                workflowText(language, "canvas.connection.kind." + kind.rawValue,
                             fallback: WorkflowCanvasPresentation.kind(kind, language: language))
            }.joined(separator: " / ")
        }
        return workflowText(language, manual ? "canvas.connection.manual" : "canvas.connection.needs",
                            arguments: ["expected": label(expected), "actual": label(supplied)])
    }
}

enum WorkflowCanvasConnectionPolicy {
    static func conflict(_ graph: WorkflowGraph, _ registry: WorkflowRegistry, _ tools: [WorkflowToolDefinition])
        -> (WorkflowConnection, [WorkflowDataKind], [WorkflowDataKind])? {
        let inferred = registry.inferredContainerKinds(in: graph, tools: tools)
        let nodes = Dictionary(graph.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for edge in graph.connections.reversed() {
            guard let source = nodes[edge.sourceNode], let target = nodes[edge.targetNode],
                  let output = registry.definition(for: source, tools: tools, inferred: inferred)?
                    .outputs.first(where: { $0.id == edge.sourcePort }),
                  let input = registry.definition(for: target, tools: tools, inferred: inferred)?
                    .inputs.first(where: { $0.id == edge.targetPort }) else { continue }
            if Set(input.kinds).isDisjoint(with: output.kinds) { return (edge, input.kinds, output.kinds) }
        }
        return nil
    }

    static func directedPorts(_ start: WorkflowPortIdentity, _ end: WorkflowPortIdentity)
        -> (output: WorkflowPortIdentity, input: WorkflowPortIdentity)? {
        guard start.input != end.input else { return nil }
        return start.input ? (end, start) : (start, end)
    }

    static func canConnect(
        graph: WorkflowGraph,
        registry: WorkflowRegistry,
        tools: [WorkflowToolDefinition],
        sourceNodeID: UUID,
        sourcePort: String,
        targetNodeID: UUID,
        targetPort: String
    ) -> Bool {
        issue(graph: graph, registry: registry, tools: tools,
              sourceNodeID: sourceNodeID, sourcePort: sourcePort,
              targetNodeID: targetNodeID, targetPort: targetPort) == nil
    }

    static func issue(
        graph: WorkflowGraph,
        registry: WorkflowRegistry,
        tools: [WorkflowToolDefinition],
        sourceNodeID: UUID,
        sourcePort: String,
        targetNodeID: UUID,
        targetPort: String
    ) -> WorkflowCanvasConnectionIssue? {
        if sourceNodeID == targetNodeID { return .sameNode }
        let inferred = registry.inferredContainerKinds(in: graph, tools: tools)
        guard let sourceNode = graph.nodes.first(where: { $0.id == sourceNodeID }),
              let targetNode = graph.nodes.first(where: { $0.id == targetNodeID }),
              let source = registry.definition(for: sourceNode, tools: tools, inferred: inferred)?.outputs.first(where: {
                  $0.id == sourcePort
              }),
              let target = registry.definition(for: targetNode, tools: tools, inferred: inferred)?.inputs.first(where: {
                  $0.id == targetPort
              }) else { return .unknownPort }
        if Set(source.kinds).isDisjoint(with: target.kinds) { return .incompatibleKind }
        if graph.connections.contains(where: {
            $0.sourceNode == sourceNodeID && $0.sourcePort == sourcePort
                && $0.targetNode == targetNodeID && $0.targetPort == targetPort
        }) { return .duplicate }
        if graph.connections.contains(where: {
            $0.targetNode == targetNodeID && $0.targetPort == targetPort
        }) { return .occupiedInput }
        if wouldCreateCycle(graph: graph, source: sourceNodeID, target: targetNodeID) { return .cycle }
        if WorkflowAssetContainer.hasSelectableInput(targetNode.operationID), targetNode.parameters["kind"] == .text("auto"),
           graph.connections.contains(where: { $0.sourceNode == targetNodeID }) {
            var proposed = graph
            proposed.connections.append(.init(sourceNode: sourceNodeID, sourcePort: sourcePort,
                                              targetNode: targetNodeID, targetPort: targetPort))
            if conflict(proposed, registry, tools) != nil { return .incompatibleKind }
        }
        return nil
    }

    private static func wouldCreateCycle(
        graph: WorkflowGraph,
        source: UUID,
        target: UUID
    ) -> Bool {
        var pending = [target]
        var visited = Set<UUID>()
        while let node = pending.popLast() {
            if node == source { return true }
            guard visited.insert(node).inserted else { continue }
            pending.append(contentsOf: graph.connections.lazy
                .filter { $0.sourceNode == node }
                .map(\.targetNode))
        }
        return false
    }
}

/// One entry per live wire receiver; discarded with that receiver. Geometry only:
/// exact endpoints and nearby excluded affordances, independent of graph semantics.
@MainActor final class WorkflowConnectionHitCache {
    private struct Key: Equatable {
        let start: CGPoint; let end: CGPoint; let ports: [CGPoint]; let controls: [CGRect]; let nodes: [CGRect]
    }
    private var key: Key?
    private var cached = Path()
    private(set) var builds = 0
    func path(for connection: WorkflowConnection, geometry: WorkflowGraphGeometry,
              portCenters: [WorkflowPortIdentity: CGPoint], excluding controls: [CGRect],
              nodeFrames: [UUID: CGRect] = [:]) -> Path {
        let ends = WorkflowConnectionGeometry.endpoints(for: connection, geometry: geometry, portCenters: portCenters, nodeFrames: nodeFrames)
        let curve = WorkflowConnectionGeometry.curve(from: ends.start, to: ends.end)
        let bounds = curve.boundingRect.insetBy(dx: -6, dy: -6)
        let ports = (Array(portCenters.values) + (nodeFrames.isEmpty ? [ends.start, ends.end] : [])).filter {
            bounds.intersects(CGRect(x: $0.x - 12, y: $0.y - 12, width: 24, height: 24))
        }.sorted { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }
        let nearby = controls.filter { bounds.intersects($0) }
        let nodes = nodeFrames.sorted { $0.key.uuidString < $1.key.uuidString }.map(\.value).filter { bounds.intersects($0) }
        let next = Key(start: ends.start, end: ends.end, ports: ports, controls: nearby, nodes: nodes)
        if next != key {
            #if DEBUG
            let start = CFAbsoluteTimeGetCurrent()
            #endif
            var hit = curve.strokedPath(StrokeStyle(lineWidth: 12, lineCap: .round))
            for point in ports { hit = hit.subtracting(Path(ellipseIn:
                CGRect(x: point.x - 12, y: point.y - 12, width: 24, height: 24))) }
            for rect in nearby { hit = hit.subtracting(Path(rect)) }
            for rect in nodes { hit = hit.subtracting(WorkflowConnectionGeometry.nodePlate(rect)) }
            key = next; cached = hit; builds += 1
            #if DEBUG
            WorkflowCanvasUpdateProbe.wireHitBuild?(CFAbsoluteTimeGetCurrent() - start)
            #endif
        }
        return cached
    }
}
