import Foundation
import Observation

extension WorkflowController {
    public func presentationStatus(for nodeID: UUID) -> WorkflowNodePresentationStatus? {
        let graphGeneration = displayGraphGeneration, toolGeneration = displayToolGeneration
        let historyGeneration = displayHistoryGeneration
        let cache = displaySnapshot
        let scope = NodeDisplaySnapshot.Scope(root: selectedGraphID, path: bodyPath,
            project: projectID, instance: projectInstanceID)
        if cache.historyPresenceScope != scope || cache.historyPresenceGeneration != historyGeneration {
            cache.hasHistory = runs.contains { $0.graph.id == selectedGraphID && !$0.steps.isEmpty }
            cache.historyPresenceScope = scope; cache.historyPresenceGeneration = historyGeneration
        }
        // New graphs have no status badges: do not introduce analysis work on that path.
        guard cache.hasHistory else { return nil }
        let defaults = services.capturedModelDefaults()
        if cache.scope != scope || cache.graphGeneration != graphGeneration || cache.toolGeneration != toolGeneration || cache.modelDefaults != defaults {
            guard let graph else { displaySnapshot = NodeDisplaySnapshot(); return nil }
            let resolved = services.freezeModels(in: graph, using: defaults)
            if cache.modelDefaults != defaults {
                cache.modelDefaults = defaults
                cache.historyGeneration = nil
            }
            var key = resolved
            key.name = ""; key.revision = graph.id; key.layout = []
            for index in key.nodes.indices { key.nodes[index].title = ""; key.nodes[index].collectionRule = nil }
            let layoutIDs = Set(graph.layout.map(\.nodeID))
            let validLayout = layoutIDs.count == graph.layout.count && layoutIDs.isSubset(of: Set(graph.nodes.map(\.id)))
            if cache.scope != scope || cache.semanticGraph != key || cache.toolGeneration != toolGeneration || cache.validLayout != validLayout {
                do {
                    let evidence = try registry.signatureEvidence(in: resolved, tools: tools)
                    cache.signatures = evidence.values; cache.signatureFailures = evidence.failures
                    cache.analysisFailure = nil
                } catch {
                    cache.signatures = [:]; cache.signatureFailures = [:]
                    cache.analysisFailure = error.localizedDescription
                }
                cache.incoming = Dictionary(grouping: graph.connections, by: \.targetNode)
                cache.semanticGraph = key; cache.validLayout = validLayout
                cache.historyGeneration = nil
                #if DEBUG
                displayAnalysisCount += 1
                #endif
            }
            cache.scope = scope; cache.graphGeneration = graphGeneration; cache.toolGeneration = toolGeneration
        }
        if cache.historyGeneration != historyGeneration {
            cache.statuses = [:]
            guard let graphID = cache.semanticGraph?.id else { return nil }
            // Preserve run/step array order. Latest display belongs to the selected root;
            // reusable upstreams belong to the actual visible graph, including nested bodies.
            typealias Index = (run: Int, step: Int)
            var latest: [UUID: Index] = [:], reusable: [UUID: Index] = [:]
            for ri in runs.indices.reversed() {
                let run = runs[ri]
                guard run.graph.id == selectedGraphID || run.graph.id == graphID else { continue }
                for si in run.steps.indices.reversed() {
                    let step = run.steps[si], id = step.node.id
                    if run.graph.id == selectedGraphID, latest[id] == nil { latest[id] = (ri, si) }
                    if run.graph.id == graphID, reusable[id] == nil,
                       cache.signatures[id] == step.signature, [.completed, .partial].contains(step.status) {
                        reusable[id] = (ri, si)
                    }
                }
            }
            cache.reusable = reusable
            cache.comparisons = [:]; cache.buildingStatuses = true
            for (id, index) in latest {
                let step = runs[index.run].steps[index.step]
                cache.statuses[id] = .init(status: step.status,
                    comparison: compareOutput(step, in: runs[index.run], cache: cache, visiting: []))
            }
            cache.buildingStatuses = false; cache.statusMemoCount = cache.comparisons.count
            cache.historyGeneration = historyGeneration
            #if DEBUG
            displayHistoryCount += 1
            #endif
        }
        return cache.statuses[nodeID]
    }

    /// Selected historical output shares the same epoch-bound analysis. The memo is
    /// limited to 128 additional records and is cleared on graph/history/tool changes.
    public func outputComparison(_ step: WorkflowStepRun, runID: UUID) -> WorkflowOutputComparison {
        _ = presentationStatus(for: step.node.id)
        guard let run = runs.first(where: { $0.id == runID }),
              run.steps.contains(where: { $0.id == step.id && $0 == step }) ||
                run.planCheckpoint?.records.contains(where: { $0.id == step.id && $0.step == step }) == true else {
            return .unavailable("The recorded output is unavailable.")
        }
        return compareOutput(step, in: run, cache: displaySnapshot, visiting: [])
    }

    private func compareOutput(_ value: WorkflowStepRun, in run: WorkflowRun,
                               cache: NodeDisplaySnapshot, visiting: Set<UUID>) -> WorkflowOutputComparison {
        let memoKey = NodeDisplaySnapshot.OutputKey(run: run.id, step: value.id)
        if let known = cache.comparisons[memoKey] { return known }
        func evaluate() -> WorkflowOutputComparison {
            if let failure = cache.analysisFailure ?? cache.signatureFailures[value.node.id] { return .unavailable(failure) }
            guard let current = cache.semanticGraph,
                  let signature = cache.signatures[value.node.id] else { return .unavailable("Missing current node signature.") }
            guard !visiting.contains(value.node.id) else { return .unavailable("Cycle in current workflow.") }
            let seen = visiting.union([value.node.id])
            let pins = run.scope?.historicalInputs ?? []
            if !pins.isEmpty, let cp = run.planCheckpoint {
                // Exact pinned boundaries are intentionally independent of newer upstream
                // runs. Compare the selected scope and its boundary edges, not those ancestors.
                let scopeIDs = Set(cp.plan.steps.map(\.id))
                var ids: Set<UUID> = [], pending = [value.node.id]
                while let id = pending.popLast(), ids.insert(id).inserted {
                    pending += run.graph.connections.filter { $0.targetNode == id && scopeIDs.contains($0.sourceNode) }.map(\.sourceNode)
                }
                func normalized(_ node: WorkflowNode) -> WorkflowNode {
                    var copy = node; copy.title = ""; copy.collectionRule = nil
                    if let kind = registry.definition(for: node, tools: tools)?.modelKind,
                       copy.parameters["modelID"] == .text(""),
                       let defaults = cache.modelDefaults, let model = WorkflowPlanBinding.identity(for: node.operationID, kind: kind, defaults: defaults) { copy.parameters["modelID"] = .text(model) }
                    return copy
                }
                for id in ids {
                    guard let now = current.nodes.first(where: { $0.id == id }),
                          let then = run.graph.nodes.first(where: { $0.id == id }) else { return .changed }
                    if normalized(now) != normalized(then) { return .changed }
                }
                let oldEdges = run.graph.connections.filter { ids.contains($0.targetNode) }
                let newEdges = current.connections.filter { ids.contains($0.targetNode) }
                guard oldEdges.count == newEdges.count, oldEdges.allSatisfy({ old in
                    newEdges.contains { $0.sourceNode == old.sourceNode && $0.sourcePort == old.sourcePort && $0.targetNode == old.targetNode && $0.targetPort == old.targetPort }
                }) else { return .changed }
            }
            for edge in cache.incoming[value.node.id] ?? [] {
                if let pin = pins.first(where: { $0.destinationNodeID == value.node.id && $0.destinationPort == edge.targetPort }) {
                    guard pin.sourcePort == edge.sourcePort,
                          let owner = runs.first(where: { $0.id == pin.sourceCall.address.runID }),
                          let call = owner.planCheckpoint?.records.first(where: { $0.address == pin.sourceCall.address && $0.id == pin.sourceCall.stepID }),
                          call.step.node.id == edge.sourceNode,
                          let output = call.step.outputs[pin.sourcePort],
                          output == run.planCheckpoint?.externalInputs[value.node.id]?[edge.targetPort],
                          output == value.inputs[edge.targetPort] else { return .unavailable("The selected historical input no longer matches its exact call.") }
                    continue
                }
                let upstreamRun: WorkflowRun, upstream: WorkflowStepRun
                if !pins.isEmpty, let record = run.planCheckpoint?.records.first(where: {
                    $0.address.path == [.node(edge.sourceNode)] && [.completed, .partial].contains($0.step.status)
                }) {
                    upstreamRun = run; upstream = record.step
                } else {
                    guard let index = cache.reusable[edge.sourceNode] else { return .missingUpstream }
                    upstreamRun = runs[index.run]; upstream = upstreamRun.steps[index.step]
                }
                guard let output = upstream.outputs[edge.sourcePort] else { return .missingUpstream }
                guard value.inputs[edge.targetPort] == output else { return .changed }
                let reason = compareOutput(upstream, in: upstreamRun, cache: cache, visiting: seen)
                if reason != .matching { return reason }
            }
            return !pins.isEmpty || signature == value.signature ? .matching : .changed
        }
        let result = evaluate()
        if cache.buildingStatuses || cache.comparisons.count < cache.statusMemoCount + 128 { cache.comparisons[memoKey] = result }
        return result
    }

    final class NodeDisplaySnapshot {
        struct Scope: Equatable {
            let root: UUID?; let path: [WorkflowBodyLocation]; let project: UUID?; let instance: UUID?
        }
        var scope: Scope?
        var modelDefaults: [String: String]?
        var historyPresenceScope: Scope?
        var historyPresenceGeneration: UInt64?
        var hasHistory = false
        var graphGeneration: UInt64?
        var toolGeneration: UInt64?
        var historyGeneration: UInt64?
        var semanticGraph: WorkflowGraph?
        var validLayout = true
        var signatures: [UUID: String] = [:]
        var signatureFailures: [UUID: String] = [:]
        var analysisFailure: String?
        var incoming: [UUID: [WorkflowConnection]] = [:]
        var statuses: [UUID: WorkflowNodePresentationStatus] = [:]
        var reusable: [UUID: (run: Int, step: Int)] = [:]
        var buildingStatuses = false
        var statusMemoCount = 0
        struct OutputKey: Hashable { let run: UUID; let step: UUID }
        var comparisons: [OutputKey: WorkflowOutputComparison] = [:]
    }

    public func latestStep(for nodeID: UUID) -> WorkflowStepRun? {
        for run in runs.reversed() where run.graph.id == selectedGraphID {
            if let step = run.steps.reversed().first(where: { $0.node.id == nodeID }) { return step }
        }
        return nil
    }
    public func isStale(_ step: WorkflowStepRun) -> Bool {
        isStale(step, using: nil)
    }
    func isStale(_ step: WorkflowStepRun, using defaults: [String: String]?) -> Bool {
        guard let editable = graph else { return true }
        let graph = services.freezeModels(in: editable, using: defaults)
        if (try? registry.signature(step.node.id, in: graph, tools: tools)) != step.signature { return true }
        func upstreamChanged(_ value: WorkflowStepRun, visited: Set<UUID>) -> Bool {
            if visited.contains(value.node.id) { return true }
            let seen = visited.union([value.node.id])
            for edge in graph.connections where edge.targetNode == value.node.id {
                guard let upstream = reusable(nodeID: edge.sourceNode, graph: graph, inputs: nil),
                      value.inputs[edge.targetPort] == upstream.outputs[edge.sourcePort],
                      !upstreamChanged(upstream, visited: seen) else { return true }
            }
            return false
        }
        return upstreamChanged(step, visited: [])
    }
    func reusable(nodeID: UUID, graph: WorkflowGraph, inputs: [String: WorkflowValue]?) -> WorkflowStepRun? {
        guard let signature = try? registry.signature(nodeID, in: graph, tools: tools) else { return nil }
        return runs.reversed().filter { $0.graph.id == graph.id }.flatMap { $0.steps.reversed() }.first {
            $0.node.id == nodeID && $0.signature == signature && [.completed, .partial].contains($0.status) && (inputs == nil || $0.inputs == inputs)
        }
    }
    func reusableResult(node: WorkflowNode, graph: WorkflowGraph,
                                inputs: [String: WorkflowValue]) async -> WorkflowStepRun? {
        guard registry.operation(node.operationID)?.definition.permitsResultReuse(for: node) == true,
              let prior = reusable(nodeID: node.id, graph: graph, inputs: inputs),
              prior.node == node, prior.status == .completed, prior.languageEnd?.interrupted != true,
              !prior.outputs.isEmpty else { return nil }
        if WorkflowModelRoutes.isImage(node.operationID) {
            guard let seed = UInt64(node.parameters["seed"]?.string ?? ""),
                  let count = node.parameters["count"]?.integer, (1...8).contains(count),
                  case .collection(let items)? = prior.outputs["output"], items.count == count,
                  items.enumerated().allSatisfy({ index, item in
                      item.asset?.kind == .image && item.error == nil && item.seed == String(seed &+ UInt64(index))
                  }) else { return nil }
        }
        // The actual node includes the resolved model, seed and operation recipe.
        // Recheck versioned assets as well as value equality. Never return a
        // previous receipt, partial collection or missing file as a new result.
        do {
            var seen = Set<WorkflowAssetReference>()
            for v in Array(inputs.values) + prior.outputs.values {
                if case .receipt = v { return nil }
                if case .collection(let items) = v, items.contains(where: { $0.asset == nil }) { return nil }
                for ref in WorkflowAssetContainer.references(in: v) where seen.insert(ref).inserted {
                    try Task.checkCancellation()
                    try await services.verifyAsset(ref)
                }
            }
            return prior
        } catch { return nil }
    }

    public func scopeBoundaries(_ selection: WorkflowGraphSelection) throws -> [WorkflowScopeBoundary] {
        guard bodyPath.isEmpty, let graph = rootGraph else { throw DIssue(code: "workflow.issue.outerRunScopeRequired") }
        return try WorkflowScopePlanner.select(graph: graph, selection: selection, tools: tools, registry: registry).boundaries
    }

    public func history(for nodeID: UUID) -> [WorkflowRun] {
        return runs.filter { run in
            belongsToSelectedWorkflow(run) && (run.graph.nodes.contains { $0.id == nodeID } ||
                run.planCheckpoint?.records.contains { $0.step.node.id == nodeID } == true)
        }
    }

    /// Read-only navigation follows a concrete call's provenance to its root.
    /// It changes presentation only, including while the frozen run is in flight.
    public func presentationRootGraphID(for runID: UUID) -> UUID? {
        guard var current = runs.first(where: { $0.id == runID }) else { return nil }
        var seen = Set<UUID>()
        while seen.insert(current.id).inserted {
            if graphs.contains(where: { $0.id == current.graph.id }) { return current.graph.id }
            guard let parentID = current.scope?.originCall?.address.runID,
                  let parent = runs.first(where: { $0.id == parentID }) else { return nil }
            current = parent
        }
        return nil
    }
    func belongsToSelectedWorkflow(_ run: WorkflowRun) -> Bool {
        var current = run, seen = Set<UUID>()
        while seen.insert(current.id).inserted {
            if current.graph.id == selectedGraphID { return true }
            guard let id = current.scope?.originCall?.address.runID,
                  let parent = runs.first(where: { $0.id == id }) else { return false }
            current = parent
        }
        return false
    }

    public func presentationStep(nodeID: UUID, runID: UUID?) -> WorkflowStepRun? {
        guard let runID else { return latestStep(for: nodeID) }
        guard let run = runs.first(where: { $0.id == runID }), belongsToSelectedWorkflow(run) else { return nil }
        return run.planCheckpoint?.records.last(where: { $0.step.node.id == nodeID })?.step
            ?? run.steps.last(where: { $0.node.id == nodeID })
    }

    public func canRerunCall(_ call: WorkflowPlanCallRecord) -> Bool {
        // Presentation hint only. The action independently validates full provenance.
        call.step.node.control == nil && call.step.inputsBound == true &&
            [.completed, .partial, .failed, .cancelled].contains(call.step.status)
    }

    /// Choices are explicit old output versions; never an implicit 'latest' binding.
    public func historicalCalls(for boundary: WorkflowScopeBoundary) -> [WorkflowPlanCallRecord] {
        runs.reversed().filter { $0.graph.id == rootGraph?.id }.flatMap { run in
            (run.planCheckpoint?.records ?? []).filter {
                $0.address.path.count == 1 && $0.step.node.id == boundary.sourceNodeID &&
                [.completed, .partial].contains($0.step.status) && $0.step.outputs[boundary.sourcePort] != nil
            }
        }
    }
}
