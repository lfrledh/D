import Foundation
import Observation

extension WorkflowController {
    public func plan(target: UUID, only: Bool) throws -> [String] {
        guard bodyPath.isEmpty else { throw DIssue(code: "workflow.issue.localGraphTemplateOnly") }
        guard let graph else { throw DIssue(code: "workflow.issue.workflowRequired") }
        let ids = try WorkflowPlanCompiler(registry: registry).compile(graph, tools: tools, target: target, only: only).steps.map(\.id)
        return try ids.map { id in
            guard let node = graph.nodes.first(where: { $0.id == id }) else { throw DIssue(code: "workflow.issue.nodeNoLongerExists") }
            if only {
                let old = graph.connections.filter { $0.targetNode == id }.contains { edge in
                    reusable(nodeID: edge.sourceNode, graph: graph, inputs: nil).map(isStale) ?? true
                }
                return "重新执行 \(node.title)；使用已就绪的上游资产版本，不重算上游。" + (old ? " 注意：包含旧输入结果。" : "")
            }
            if registry.operation(node.operationID)?.definition.permitsResultReuse(for: node) == true, let step = reusable(nodeID: id, graph: services.freezeModels(in: graph), inputs: nil) { return "检查后复用 \(node.title)（\(step.id.uuidString.prefix(8))）；若输入版本不同则重新执行。" }
            if registry.operation(node.operationID)?.definition.executionEffect == .human { return "等待人工确认：\(node.title)；不会自动启动后续生成。" }
            return "执行：\(node.title)"
        }
    }

    /// Check the full candidate without changing the published controller.
    /// The store overlays our edits on the actual asset and library indexes.
    func admitRuns(_ proposed: [WorkflowRun], stages: [WorkflowBatchStage]? = nil,
                           submissions: [WorkflowContainerSubmission]? = nil,
                           requests: [WorkflowAssetCollectionRequest]? = nil, dispatching: UUID? = nil) async throws {
        let generation = contentGeneration
        // The first durable snapshot lacks the future step records. Budget
        // the known top-level records and compatibility projection in memory
        // only. Never invent outputs or execute unselected control bodies.
        var projected = proposed
        for i in projected.indices {
            guard i >= runs.count || proposed[i].id == dispatching || proposed[i].planCheckpoint != runs[i].planCheckpoint,
                  var cp = proposed[i].planCheckpoint else { continue }
            let recorded = Dictionary(cp.records.indices.map { (cp.records[$0].address, $0) },
                                      uniquingKeysWith: { first, _ in first })
            let lookup = WorkflowBatchSeedLookup(cp.batchSeeds)
            for step in cp.plan.steps {
                let address = WorkflowExecutionAddress(runID: cp.runID, path: [.node(step.id)])
                if let index = recorded[address] {
                    if cp.records[index].step.inputsBound != true, let inputs = cp.externalInputs[step.id] {
                        cp.records[index].step.inputs = inputs
                        cp.records[index].step.inputsBound = true
                    }
                    continue
                }
                let signature = step.sourceSignature ?? "\(cp.plan.graphID.uuidString.lowercased()):\(cp.plan.graphRevision.uuidString.lowercased())"
                var record = WorkflowStepRun(node: lookup.applying(to: step.node, at: address), signature: signature)
                record.inputs = cp.externalInputs[step.id] ?? [:]
                record.inputsBound = true
                cp.records.append(.init(address: address, step: record))
            }
            projected[i].steps = cp.records.filter { $0.address.path.count == 1 }.map(\.step)
            projected[i].planCheckpoint = cp
        }
        try await services.store.checkWorkflowCapacity(graphs: graphs, runs: proposed, projected: projected, tools: tools,
            batchStages: stages ?? batchStages, submissions: submissions ?? containerSubmissions,
            requests: requests ?? collectionRequests)
        try Task.checkCancellation()
        guard !closed, !closing, !(isRunning && cancelled) else { throw CancellationError() }
        guard generation == contentGeneration else {
            throw DIssue(code: "project.failure.workflowChangedBeforeSave")
        }
    }

    /// Freeze and authorize a finite stage. No inference happens until its ledger is durable.
    @discardableResult public func createBatchStage(
        selection: WorkflowGraphSelection, pins: [WorkflowHistoricalInput], repetitions: Int,
        expectedGraphID: UUID, expectedRevision: UUID, seedStrategy: WorkflowBatchSeedStrategy = .fixed
    ) async throws -> UUID {
        guard canEditCanvas, !isRunning, !isSaving, !hasPendingSaves, bodyPath.isEmpty,
              let original = rootGraph, original.id == expectedGraphID, original.revision == expectedRevision,
              (1...64).contains(repetitions), runs.count + repetitions <= ProjectStorageBudget.workflowRuns else {
            throw DIssue(code: "workflow.issue.batchStartUnavailable")
        }
        isRunning = true; cancelled = false; defer { isRunning = false }
        let defaults = services.capturedModelDefaults(), frozen = services.freezeModels(in: original, using: defaults)
        let plan = try WorkflowScopePlanner.rebuild(graph: frozen, selection: selection, modelDefaults: defaults, tools: tools, registry: registry)
        let arguments = try publicArguments(plan, graph: frozen)
        let sourceIDs = Set(pins.map { $0.sourceCall.address.runID })
        let sources = try runs.filter { sourceIDs.contains($0.id) }.map { try WorkflowArchiveInspection.scopeSource($0, tools: tools, registry: registry) }
        let target: UUID
        switch selection { case .through(let id), .only(let id), .downstream(let id, _): target = id }
        var additions: [WorkflowRun] = []
        let seeds = try WorkflowBatchSeedSchedule.allocate(plan: plan, strategy: seedStrategy,
            count: repetitions, registry: registry, nextSeed: batchSeedSource)
        for index in 0..<repetitions {
            var cp = WorkflowPlanCheckpoint(plan: plan, arguments: arguments); cp.modelDefaults = defaults
            services.captureBindings(&cp)
            cp.batchSeeds = seeds[index]
            cp.externalInputs = try WorkflowScopePlanner.resolveHistoricalInputs(pins,
                destination: .init(graph: frozen, selection: selection, checkpoint: cp),
                sources: sources, tools: tools, registry: registry)
            var run = WorkflowRun(id: cp.runID, graph: frozen, targetNodeID: target)
            run.planCheckpoint = cp
            run.scope = .init(selection: selection, historicalInputs: pins, recomputeSelected: true)
            additions.append(run)
        }
        return try await registerBatchStage(name: original.name, repetitions: repetitions, parents: [], additions: additions, seedStrategy: seedStrategy)
    }

    /// Each selected, settled attempt is one typed bundle, including list values and all join inputs.
    public func containerSubmission(forParent runID: UUID) -> WorkflowContainerSubmission? {
        containerSubmissions.first { $0.choices.contains { $0.call.address.runID == runID && !$0.selectedIDs.isEmpty } }
    }
    public func batchContinuationIssue(_ runID: UUID) -> DIssue? {
        if containerSubmission(forParent: runID) != nil { return DIssue("Continue this container’s saved stage; its parent cannot be dispatched twice.", code: "workflow.batch.issue.continuationExists") }
        guard let run = runs.first(where: { $0.id == runID }) else { return DIssue("Original attempt is unavailable.", code: "workflow.batch.issue.unavailableRun") }
        do { _ = try WorkflowBatchValidation.acceptedPrefix(run); return nil }
        catch { return DIssue.presentation(for: error) ?? DIssue(error.localizedDescription, code: "workflow.stepStatus.failed") }
    }

    @discardableResult public func createNextBatchStage(parentRunIDs: [UUID], repetitions: Int,
                                                       seedStrategy: WorkflowBatchSeedStrategy = .fixed) async throws -> UUID {
        guard !closed, !closing, !isRunning, !isSaving, !hasPendingSaves, !externalOperationBusy(),
              readOnlyReason == nil, !toolPublicationBusy, (1...64).contains(repetitions),
              !parentRunIDs.isEmpty, Set(parentRunIDs).count == parentRunIDs.count,
              parentRunIDs.count <= 256 / repetitions, runs.count + parentRunIDs.count * repetitions <= ProjectStorageBudget.workflowRuns else {
            throw DIssue(code: "workflow.issue.batchAdoptedSelectionRequired")
        }
        isRunning = true; cancelled = false; defer { isRunning = false }
        let known = Set(batchStages.flatMap(\.attempts).map(\.runID))
        var additions: [WorkflowRun] = []
        for id in parentRunIDs {
            guard containerSubmission(forParent: id) == nil else { throw DIssue("Use the container’s saved continuation instead of creating another stage.", code: "workflow.batch.issue.continuationExists") }
            guard known.contains(id), let parent = runs.first(where: { $0.id == id }) else { throw DIssue(code: "workflow.issue.batchParentNotSaved") }
            try WorkflowArchiveInspection.validateRun(parent, tools: tools, registry: registry)
            let cp = try WorkflowBatchValidation.acceptedPrefix(parent)
            let seeds = try WorkflowBatchSeedSchedule.allocate(plan: cp.plan, parent: cp, strategy: seedStrategy,
                count: repetitions, registry: registry, nextSeed: batchSeedSource)
            for index in 0..<repetitions {
                var child = try WorkflowBatchValidation.continuation(of: parent)
                child.planCheckpoint?.batchSeeds = seeds[index]
                additions.append(child)
            }
        }
        return try await registerBatchStage(name: "Continuation batch", repetitions: repetitions, parents: parentRunIDs, additions: additions, seedStrategy: seedStrategy, systemTitle: .continuation)
    }

    private func registerBatchStage(name: String, repetitions: Int, parents: [UUID], additions: [WorkflowRun],
                                    seedStrategy: WorkflowBatchSeedStrategy = .fixed, systemTitle: WorkflowBatchStage.SystemTitle? = nil) async throws -> UUID {
        let stage = WorkflowBatchStage(name: name, repetitions: repetitions, parentRunIDs: parents,
            attempts: additions.enumerated().map { .init(ordinal: $0.offset + 1, runID: $0.element.id) }, seedStrategy: seedStrategy, systemTitle: systemTitle)
        try WorkflowArchiveInspection.validateScopeHistory(runs + additions, tools: tools, registry: registry)
        try WorkflowBatchValidation.validate(batchStages + [stage], runs: runs + additions, registry: registry)
        try await admitRuns(runs + additions, stages: batchStages + [stage])
        runs.append(contentsOf: additions); batchStages.append(stage)
        do { try await persist() }
        catch {
            // Retain the exact dispatch IDs for save-only recovery; no computation has run.
            batchStages[batchStages.count - 1].state = .savingBlocked
            reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed"))
            throw error
        }
        await onChange()
        return stage.id
    }

    public func runBatchStage(_ id: UUID) async {
        guard !closed, !closing, !isRunning, !toolPublicationBusy, !externalOperationBusy(),
              readOnlyReason == nil, !hasPendingSaves,
              let si = batchStages.firstIndex(where: { $0.id == id }),
              ![.finished, .cancelled].contains(batchStages[si].state) else { return }
        isRunning = true; activeBatchID = id; cancelled = false; batchPauseRequested = false; errorMessage = nil
        defer {
            isRunning = false; activeBatchID = nil; activeRunID = nil; activeExecutor = nil
            editingOriginalID = nil; editingCopies = [:]; streamingText = ""; streamingStepID = nil
        }
        do {
            try WorkflowBatchValidation.validate(batchStages, runs: runs, registry: registry)
            // A queued attempt may outlive the original admission. Recheck the
            // actual archive before claiming it, including after earlier results.
            for ai in batchStages[si].attempts.indices {
                if cancelled || batchPauseRequested { break }
                guard batchStages[si].attempts[ai].state == .queued else { continue }
                let runID = batchStages[si].attempts[ai].runID
                guard let ri = runs.firstIndex(where: { $0.id == runID }), let cp = runs[ri].planCheckpoint,
                      cp.state == .ready else { throw DIssue(code: "workflow.issue.queuedRecoveryAlreadyDispatched") }
                do {
                    try await admitRuns(runs, dispatching: runID)
                } catch where cancelled {
                    // Stop may arrive while the store is checking capacity. Settle
                    // all queued runs below and save the ledger as one change.
                    if !(error is CancellationError) {
                        reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed"))
                    }
                    break
                }
                if cancelled || batchPauseRequested { break }
                batchStages[si].state = .running
                activeRunID = runID; editingOriginalID = editingRootID(for: runs[ri]); editingCopies = [:]
                batchStages[si].attempts[ai].state = .dispatched
                batchStages[si].attempts[ai].startedAt = Date()
                try await persist() // Dispatch claim before any model admission.
                let clock = ContinuousClock(), start = ContinuousClock.now
                var failure: (any Error)?
                do { try await executePlan(runID: runID) } catch { failure = error }
                await finishExecution(failure) // Includes release/drain before the next dispatch.
                let elapsed = start.duration(to: clock.now).components
                batchStages[si].attempts[ai].activeSeconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                activeExecutor = nil
                batchStages[si].attempts[ai].state = batchAttemptState(runs[ri])
                if hasPendingSaves || runs[ri].status == .saving {
                    batchStages[si].attempts[ai].state = .savingBlocked
                    batchStages[si].state = .savingBlocked
                    break
                }
                try await persist() // A durable waiting/completed result permits the next attempt.
                if runs[ri].planCheckpoint?.state == .paused || (failure != nil && (!(runs[ri].planCheckpoint.map { WorkflowAssetContainer.containsFilter($0.plan) } ?? false) || ![.failed, .cancelled, .rejected].contains(runs[ri].status))) {
                    batchPauseRequested = true; break
                }
            }
            if cancelled {
                for ai in batchStages[si].attempts.indices where batchStages[si].attempts[ai].state == .queued {
                    batchStages[si].attempts[ai].state = .cancelled
                    if let ri = runs.firstIndex(where: { $0.id == batchStages[si].attempts[ai].runID }) {
                        runs[ri].status = .cancelled; runs[ri].planCheckpoint?.state = .cancelled
                    }
                }
                batchStages[si].state = .cancelled
            } else if batchStages[si].state != .savingBlocked {
                let unfinished: Set<WorkflowBatchAttempt.State> = [.queued, .dispatched, .interrupted, .savingBlocked]
                batchStages[si].state = batchStages[si].attempts.contains { unfinished.contains($0.state) } ? .paused : .finished
            }
            if !hasPendingSaves { try await persist() }
        } catch {
            batchStages[si].state = cancelled ? .cancelled : (hasPendingSaves ? .savingBlocked : .paused)
            reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed"))
        }
        await onChange()
    }

    /// Stop only undispatched attempts. Completed/waiting results and adopted
    /// prefixes remain byte-for-byte intact; failed persistence keeps this intent.
    public func stopBatchQueue(_ id: UUID) async {
        guard !closed, !closing, !isRunning, !isSaving, !toolPublicationBusy,
              !externalOperationBusy(), readOnlyReason == nil, !hasPendingSaves,
              let si = batchStages.firstIndex(where: { $0.id == id }),
              [.queued, .paused].contains(batchStages[si].state),
              batchStages[si].attempts.contains(where: { $0.state == .queued }) else { return }
        isRunning = true; defer { isRunning = false }
        do {
            try WorkflowBatchValidation.validate(batchStages, runs: runs, registry: registry)
            let queued = batchStages[si].attempts.filter { $0.state == .queued }
            // Validate all identities before changing any record.
            guard queued.allSatisfy({ attempt in runs.contains { $0.id == attempt.runID && $0.planCheckpoint?.state == .ready } }) else {
                throw DIssue(code: "workflow.issue.queuedCancelAlreadyDispatched")
            }
            for ai in batchStages[si].attempts.indices where batchStages[si].attempts[ai].state == .queued {
                let ri = runs.firstIndex { $0.id == batchStages[si].attempts[ai].runID }!
                runs[ri].status = .cancelled; runs[ri].planCheckpoint?.state = .cancelled
                batchStages[si].attempts[ai].state = .cancelled
            }
            batchStages[si].state = .cancelled
            try await persist(); errorMessage = nil; await onChange()
        } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }

    func batchAttemptState(_ run: WorkflowRun) -> WorkflowBatchAttempt.State {
        switch run.status {
        case .completed, .partial: .completed
        case .waiting: .waiting
        case .failed: .failed
        case .cancelled, .rejected: .cancelled
        case .saving: .savingBlocked
        case .queued: .queued
        default: .interrupted
        }
    }

    public func retryBatchSaving(_ id: UUID) async {
        guard !closed, !closing, !isRunning, !isSaving, !toolPublicationBusy, readOnlyReason == nil,
              let si = batchStages.firstIndex(where: { $0.id == id }) else { return }
        let wasCancelled = batchStages[si].state == .cancelled
        let recoveringAttemptIDs = Set(batchStages[si].attempts.filter {
            [.savingBlocked, .dispatched].contains($0.state)
        }.map(\.id))
        isRunning = true; defer { isRunning = false }
        do {
            for ai in batchStages[si].attempts.indices {
                guard let ri = runs.firstIndex(where: { $0.id == batchStages[si].attempts[ai].runID }),
                      var cp = runs[ri].planCheckpoint else { throw DIssue(code: "workflow.issue.batchCheckpointMissing") }
                for record in cp.records where services.hasPendingPublication(stepID: record.id) {
                    guard record.step.status == .saving else {
                        throw DIssue(code: "workflow.issue.humanDecisionNotSaved")
                    }
                    guard let context = services.retainedPublicationContext(stepID: record.id),
                          context.node == record.step.node, context.inputs == record.step.inputs,
                          context.address == record.address else { throw DIssue(code: "workflow.issue.pendingSaveCallMismatch") }
                    let saver = WorkflowPlanExecutor(registry: registry, executeCall: { _ in throw DIssue(code: "workflow.issue.saveRecoveryNoComputation") },
                        save: { [unowned self] value in self.capture(value, runIndex: ri); try await self.persist() })
                    do {
                        do {
                            let outputs = try await services.retryWorkflowPublications(context)
                            cp = try await saver.restorePublication(cp, stepID: record.id, outputs: outputs)
                        } catch let failure as WorkflowOutputValidationFailure {
                            cp = try await saver.restorePublicationFailure(cp, stepID: record.id, failure: failure)
                        }
                    } catch { if let latest = saver.checkpoint { capture(latest, runIndex: ri) }; throw error }
                    capture(cp, runIndex: ri); services.acknowledgePublication(stepID: record.id)
                }
                if cp.state == .saving {
                    let saver = WorkflowPlanExecutor(registry: registry, executeCall: { _ in throw DIssue(code: "workflow.issue.saveRecoveryNoNodeExecution") },
                        save: { [unowned self] value in self.capture(value, runIndex: ri); try await self.persist() })
                    var saved = try await saver.saveOnly(cp)
                    if saved.state == .running { saved.state = .ready }
                    capture(saved, runIndex: ri)
                }
                if [.savingBlocked, .dispatched].contains(batchStages[si].attempts[ai].state) {
                    batchStages[si].attempts[ai].state = batchAttemptState(runs[ri])
                }
            }
            batchStages[si].state = wasCancelled ? .cancelled : .paused
            try await persist()
            // A previous publication may already be in the checkpoint when its history save failed.
            // Release retained bookkeeping only after this durable retry has succeeded.
            for attempt in batchStages[si].attempts {
                for record in runs.first(where: { $0.id == attempt.runID })?.planCheckpoint?.records ?? []
                    where [.completed, .partial, .failed].contains(record.step.status) && !services.hasPendingPublication(stepID: record.id) {
                    services.acknowledgePublication(stepID: record.id)
                }
            }
            errorMessage = nil; await onChange()
        } catch {
            // A restored checkpoint may be durable before the final batch ledger is.
            // Preserve the save-only entry without undoing output identity or cancellation.
            for ai in batchStages[si].attempts.indices where recoveringAttemptIDs.contains(batchStages[si].attempts[ai].id) {
                batchStages[si].attempts[ai].state = .savingBlocked
            }
            reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed"))
            batchStages[si].state = wasCancelled ? .cancelled : .savingBlocked
        }
    }

    /// An uncertain/crashed or failed dispatch is retained; retry is a newly authorized attempt.
    @discardableResult public func retryBatchAttempt(_ runID: UUID) async throws -> UUID {
        guard !closed, !closing, !isRunning, !isSaving, !hasPendingSaves, !externalOperationBusy(),
              readOnlyReason == nil, !toolPublicationBusy,
              batchStages.flatMap(\.attempts).contains(where: { $0.runID == runID && [.failed, .interrupted].contains($0.state) }),
              let old = runs.first(where: { $0.id == runID }), var cp = old.planCheckpoint else {
            throw DIssue(code: "workflow.issue.attemptCannotRecompute")
        }
        isRunning = true; cancelled = false; defer { isRunning = false }
        var replacement: WorkflowRun
        let parents: [UUID]
        let strategy = batchStages.first(where: { $0.attempts.contains(where: { $0.runID == runID }) })?.seedStrategy ?? .fixed
        var parentCheckpoint: WorkflowPlanCheckpoint?
        if let source = old.batchParent {
            guard let parent = runs.first(where: { $0.id == source.runID }),
                  let parentCP = parent.planCheckpoint, try WorkflowBatchValidation.digest(parentCP) == source.checkpointDigest else {
                throw DIssue(code: "workflow.issue.originalStageInputsChanged")
            }
            replacement = try WorkflowBatchValidation.continuation(of: parent); parents = [parent.id]
            parentCheckpoint = parentCP
        } else {
            cp.runID = UUID(); cp.records = []; cp.outputs = [:]; cp.state = .ready; cp.error = nil
            replacement = WorkflowRun(id: cp.runID, graph: old.graph, targetNodeID: old.targetNodeID)
            replacement.scope = old.scope; replacement.planCheckpoint = cp; parents = []
        }
        replacement.planCheckpoint?.batchSeeds = try WorkflowBatchSeedSchedule.allocate(plan: cp.plan, parent: parentCheckpoint,
            strategy: strategy, count: 1, registry: registry, nextSeed: batchSeedSource)[0]
        return try await registerBatchStage(name: "Retry batch", repetitions: 1, parents: parents, additions: [replacement], seedStrategy: strategy, systemTitle: .retry)
    }

    public func run(target: UUID, only: Bool) async {
        guard !externalOperationBusy() else { reportIssue(.init("请先结束录音或恢复保存，再运行流程。", code: "workflow.controller.recordingBeforeRun")); return }
        guard bodyPath.isEmpty else { reportIssue(.init("请返回外层运行；不能把局部模板当作独立调用。", code: "workflow.controller.outerWorkflowRequired")); return }
        guard !closed, !closing, !isRunning, !toolPublicationBusy, readOnlyReason == nil, let original = graph else { return }
        guard !hasPendingSaves else { reportIssue(.init("请先恢复保存，避免重复计算。", code: "workflow.controller.recoverSaveBeforeCompute")); return }
        editingOriginalID = original.id; editingCopies = [:]
        isRunning = true; cancelled = false; batchPauseRequested = false; errorMessage = nil
        defer { editingOriginalID = nil; editingCopies = [:]; isRunning = false; activeRunID = nil; activeExecutor = nil; streamingText = ""; streamingStepID = nil }
        var failure: (any Error)?
        do {
            let defaults = services.capturedModelDefaults()
            let frozen = services.freezeModels(in: original, using: defaults)
            let compiled = try WorkflowPlanCompiler(registry: registry).compile(frozen, tools: tools, target: target, only: only)
            let plan = try WorkflowPlanBinding.freeze(compiled, defaults: defaults, registry: registry)
            var arguments: [String: WorkflowDatum] = [:]
            for field in plan.interface.inputs {
                if let input = frozen.nodes.first(where: { $0.operationID == "d.value.input" && $0.parameters["publicName"]?.string == field.name }), let value = input.dataConfiguration?.value {
                    try value.validate(as: field.type); arguments[field.name] = value
                } else if field.required { throw DIssue(code: "workflow.issue.publicInputMissing", arguments: ["name": String(describing: field.name)]) }
            }
            var checkpoint = WorkflowPlanCheckpoint(plan: plan, arguments: arguments)
            checkpoint.modelDefaults = defaults
            services.captureBindings(&checkpoint)
            if WorkflowBatchSeedSchedule.containsProjectRandom(in: plan) {
                checkpoint.batchSeeds = try WorkflowBatchSeedSchedule.allocate(plan: plan, strategy: .fixed,
                    count: 1, registry: registry, nextSeed: batchSeedSource, singleRun: true)[0]
            }
            if only {
                guard let node = frozen.nodes.first(where: { $0.id == target }) else { throw DIssue(code: "workflow.issue.nodeMissing") }
                checkpoint.externalInputs[target] = try inputs(for: node, run: .init(graph: frozen, targetNodeID: target))
                let address = WorkflowExecutionAddress(runID: checkpoint.runID, path: [.node(target)])
                let runtimeNode = WorkflowBatchSeedLookup(checkpoint.batchSeeds).applying(to: plan.steps[0].node, at: address)
                var requested = WorkflowStepRun(node: runtimeNode, signature: plan.steps[0].sourceSignature ?? "")
                requested.repeatRequested = true
                checkpoint.records = [.init(address: address, step: requested)]
            }
            var run = WorkflowRun(id: checkpoint.runID, graph: frozen, targetNodeID: target, status: .running)
            run.planCheckpoint = checkpoint
            run.steps = checkpoint.records.filter { $0.address.path.count == 1 }.map(\.step)
            try await persistNewRun(run)
            try await executePlan(runID: run.id, force: only ? target : nil)
        } catch { failure = error }
        await finishExecution(failure)
    }

    public func runScoped(_ selection: WorkflowGraphSelection, pins: [WorkflowHistoricalInput],
                          expectedGraphID: UUID, expectedRevision: UUID) async {
        guard !externalOperationBusy(), !closed, !closing, !isRunning, !toolPublicationBusy, readOnlyReason == nil,
              !hasPendingSaves, bodyPath.isEmpty, let original = rootGraph,
              original.id == expectedGraphID, original.revision == expectedRevision else {
            reportIssue(.init("运行范围或原图已改变，或当前有未完成操作；请重新确认。", code: "workflow.controller.runScopeChanged")); return
        }
        editingOriginalID = original.id; editingCopies = [:]
        isRunning = true; cancelled = false; batchPauseRequested = false; errorMessage = nil
        defer { editingOriginalID = nil; editingCopies = [:]; isRunning = false; activeRunID = nil; activeExecutor = nil; streamingText = ""; streamingStepID = nil }
        var failure: (any Error)?
        do {
            let defaults = services.capturedModelDefaults(), frozen = services.freezeModels(in: original, using: defaults)
            let plan = try WorkflowScopePlanner.rebuild(graph: frozen, selection: selection, modelDefaults: defaults,
                tools: tools, registry: registry)
            var checkpoint = WorkflowPlanCheckpoint(plan: plan, arguments: try publicArguments(plan, graph: frozen))
            checkpoint.modelDefaults = defaults
            services.captureBindings(&checkpoint)
            if WorkflowBatchSeedSchedule.containsProjectRandom(in: plan) {
                checkpoint.batchSeeds = try WorkflowBatchSeedSchedule.allocate(plan: plan, strategy: .fixed,
                    count: 1, registry: registry, nextSeed: batchSeedSource, singleRun: true)[0]
            }
            let sourceIDs = Set(pins.map { $0.sourceCall.address.runID })
            let sources = try runs.filter { sourceIDs.contains($0.id) }.map {
                try WorkflowArchiveInspection.scopeSource($0, tools: tools, registry: registry)
            }
            checkpoint.externalInputs = try WorkflowScopePlanner.resolveHistoricalInputs(pins,
                destination: .init(graph: frozen, selection: selection, checkpoint: checkpoint),
                sources: sources, tools: tools, registry: registry)
            let target: UUID, recompute: Bool
            switch selection {
            case .through(let id): target = id; recompute = false
            case .only(let id), .downstream(let id, _): target = id; recompute = true
            }
            var run = WorkflowRun(id: checkpoint.runID, graph: frozen, targetNodeID: target, status: .running)
            run.scope = .init(selection: selection, historicalInputs: pins, recomputeSelected: recompute)
            run.planCheckpoint = checkpoint
            try WorkflowArchiveInspection.validateScopeHistory(runs + [run], tools: tools, registry: registry)
            try await persistNewRun(run); try await executePlan(runID: run.id)
        } catch { failure = error }
        await finishExecution(failure)
    }

    /// A selected concrete call becomes a new run on its frozen local graph.
    /// It does not mutate or resume the original Map item, Loop iteration or waiting task.
    public func rerunCall(_ reference: WorkflowCallReference) async {
        guard !externalOperationBusy(), !closed, !closing, !isRunning, !toolPublicationBusy, readOnlyReason == nil, !hasPendingSaves else { return }
        editingOriginalID = runs.first(where: { $0.id == reference.address.runID }).flatMap { editingRootID(for: $0) }; editingCopies = [:]
        isRunning = true; cancelled = false; batchPauseRequested = false; errorMessage = nil
        defer { editingOriginalID = nil; editingCopies = [:]; isRunning = false; activeRunID = nil; activeExecutor = nil; streamingText = ""; streamingStepID = nil }
        var failure: (any Error)?
        do {
            guard let old = runs.first(where: { $0.id == reference.address.runID }) else { throw DIssue(code: "workflow.issue.originalCallMissing") }
            try WorkflowArchiveInspection.validateScopeHistory(runs, tools: tools, registry: registry)
            let source = try WorkflowArchiveInspection.scopeSource(old, tools: tools, registry: registry)
            let resolved = try WorkflowScopePlanner.resolveCall(reference, source: source, tools: tools, registry: registry)
            guard let node = resolved.plan.steps.first?.node else { throw DIssue(code: "workflow.issue.emptyConcreteCall") }
            var checkpoint = WorkflowPlanCheckpoint(plan: resolved.plan, arguments: resolved.arguments)
            checkpoint.modelDefaults = resolved.modelDefaults; checkpoint.externalInputs = resolved.externalInputs
            services.captureBindings(&checkpoint)
            var run = WorkflowRun(id: checkpoint.runID, graph: resolved.graph, targetNodeID: node.id, status: .running)
            run.scope = .init(selection: .only(node.id), originCall: reference, recomputeSelected: true)
            run.planCheckpoint = checkpoint
            try WorkflowArchiveInspection.validateScopeHistory(runs + [run], tools: tools, registry: registry)
            try await persistNewRun(run); try await executePlan(runID: run.id)
        } catch { failure = error }
        await finishExecution(failure)
    }

    private func publicArguments(_ plan: WorkflowPlan, graph: WorkflowGraph) throws -> [String: WorkflowDatum] {
        var result: [String: WorkflowDatum] = [:]
        for field in plan.interface.inputs {
            if let input = graph.nodes.first(where: { $0.operationID == "d.value.input" && $0.parameters["publicName"]?.string == field.name }),
               let value = input.dataConfiguration?.value {
                try value.validate(as: field.type); result[field.name] = value
            } else if field.required { throw DIssue(code: "workflow.issue.publicInputMissing", arguments: ["name": String(describing: field.name)]) }
        }
        return result
    }

    func inputs(for node: WorkflowNode, run: WorkflowRun) throws -> [String: WorkflowValue] {
        var result: [String: WorkflowValue] = [:]
        for edge in run.graph.connections where edge.targetNode == node.id {
            let source = run.steps.last { $0.node.id == edge.sourceNode && [.completed, .partial].contains($0.status) }
                ?? reusable(nodeID: edge.sourceNode, graph: run.graph, inputs: nil)
            guard let value = source?.outputs[edge.sourcePort] else {
                throw DIssue(nodeID: node.id, port: edge.targetPort, code: "workflow.validation.connectedInputNotReady")
            }
            result[edge.targetPort] = value
        }
        try registry.validateInputs(result, node: node, connectedPorts: Set(run.graph.connections.filter { $0.targetNode == node.id }.map(\.targetPort)))
        return result
    }
    func capture(_ checkpoint: WorkflowPlanCheckpoint, runIndex: Int) {
        registerCollectionEvents(checkpoint.records, previous: runs[runIndex].planCheckpoint?.records ?? [])
        var updated = runs[runIndex]
        updated.planCheckpoint = checkpoint
        // Top-level compatibility projection; nested records remain in the checkpoint.
        updated.steps = checkpoint.records.filter { $0.address.path.count == 1 }.map(\.step)
        switch checkpoint.state {
        case .ready: updated.status = .queued
        case .running: updated.status = cancelled ? .cancelling : .running
        case .paused, .waiting: updated.status = .waiting
        case .completed: updated.status = .completed
        case .failed: updated.status = .failed
        case .cancelled: updated.status = checkpoint.records.contains { $0.step.status == .rejected } ? .rejected : .cancelled
        case .saving: updated.status = .saving
        case .interrupted: updated.status = .interrupted
        }
        // The executor returns its last persisted checkpoint. Replaying it must
        // not mark the project dirty or acknowledge a newer edit as saved.
        if updated != runs[runIndex] { runs[runIndex] = updated }
    }
    func executePlan(runID: UUID, force: UUID? = nil, confirmedExportStep: UUID? = nil) async throws {
        guard let ri = runs.firstIndex(where: { $0.id == runID }), let checkpoint = runs[ri].planCheckpoint else { throw DIssue(code: "workflow.issue.structuredCheckpointMissing") }
        if cancelled {
            var stopped = checkpoint; stopped.state = .cancelled
            for i in stopped.records.indices where [.queued, .running].contains(stopped.records[i].step.status) { stopped.records[i].step.status = .cancelled }
            capture(stopped, runIndex: ri); try await persist(); return
        }
        try services.beginPlan(checkpoint: checkpoint, confirmedExportStep: confirmedExportStep)
        defer { services.clearPlanBindings() }
        let executor = WorkflowPlanExecutor(registry: registry, executeCall: { [unowned self] context in
            self.progressMessage = context.node.title
            let top = context.address?.path.count == 1
            let record = self.activeExecutor?.checkpoint?.records.first { $0.step.id == context.stepID }
            if top, self.runs[ri].scope?.recomputeSelected != true, force != context.node.id, record?.step.repeatRequested != true, record?.step.outputs.isEmpty == true, !services.hasPendingSaves,
               let cached = await self.reusableResult(node: context.node, graph: self.runs[ri].graph, inputs: context.inputs),
               cached.id != context.stepID {
                try Task.checkCancellation()
                guard !self.cancelled else { throw CancellationError() }
                return .outputs(cached.outputs)
            }
            if let confirmedExportStep, context.stepID != confirmedExportStep {
                throw DIssue("Retry target changed.", code: "workflow.controller.changedWorkflowSnapshot")
            }
            // Recheck only the reached call, after reuse. Pending publications
            // and complete candidate sets must be recoverable without the model.
            let candidates = self.services.retainedCandidates(stepID: context.stepID) ?? context.retryCandidates
            if !self.services.hasPendingPublication(stepID: context.stepID),
               candidates?.allSatisfy({ $0.asset != nil }) != true,
               let issue = self.frozenModelIssue(context.node, owner: context.node.id) {
                throw issue
            }
            let outcome = try await self.services.executeCall(context)
            // finish() persists the receipt before honoring this pause. A second
            // effect, including another export, requires a separate resume.
            if confirmedExportStep != nil { self.activeExecutor?.requestPause() }
            return outcome
        }, save: { [unowned self] value in
            self.capture(value, runIndex: ri)
            try await self.persist()
        }, executionRecords: { [unowned self] in self.services.executionRecords(for: $0) })
        activeExecutor = executor
        executor.pauseAvailabilityChanged = { [weak self, weak executor] ready in
            guard let self, self.activeExecutor === executor else { return }
            self.presentationHasExecutor = ready
        }
        do {
            let result = try await executor.execute(checkpoint)
            capture(result, runIndex: ri)
            setProgress(.init(result.state == .waiting ? "waitingDecision" : result.state == .paused ? "paused" : "runSaved"))
        } catch {
            if let latest = executor.checkpoint { capture(latest, runIndex: ri) }
            throw error
        }
    }
    /// Convert an old run only on explicit resume. No new Call is added or executed here.
    func checkpointForResume(_ index: Int) throws -> WorkflowPlanCheckpoint {
        if let checkpoint = runs[index].planCheckpoint { return try WorkflowPlanExecutor.preparingRetry(checkpoint) }
        let run = runs[index]
        let full = try WorkflowPlanCompiler(registry: registry).compile(run.graph, tools: tools, target: run.targetNodeID,
            only: run.steps.count == 1 && run.steps.first?.node.id == run.targetNodeID)
        var checkpoint = WorkflowPlanCheckpoint(runID: run.id, plan: full)
        checkpoint.records = run.steps.map { .init(address: .init(runID: run.id, path: [.node($0.node.id)]), step: $0) }
        if full.steps.count == 1, let step = run.steps.first { checkpoint.externalInputs[step.node.id] = step.inputs }
        checkpoint.state = run.status == .saving ? .saving : .ready
        return try WorkflowPlanExecutor.preparingRetry(checkpoint)
    }
    public func pause() {
        guard canPausePresentation else { return }
        batchPauseRequested = true
        if activeBatchID == nil { activeExecutor?.requestPause() }
        setProgress(.init(activeBatchID == nil ? "pausePending" : "batchPausePending"))
    }

    /// A cancellation is terminal only after the operation drained and its model leases were released.
    func finishExecution(_ failure: (any Error)?) async {
        await services.finish()
        let failedRun = runs.first { $0.id == activeRunID && ($0.status == .failed || $0.status == .saving) &&
            $0.planCheckpoint?.records.contains(where: { $0.address.path.count == 1 && $0.step.status == .failed }) == true }
        if let failedRun {
            errorMessage = failedRun.planCheckpoint?.error ?? failedRun.steps.last(where: { $0.status == .failed })?.error
            if let failure, !(failure is CancellationError),
               errorMessage?.contains(failure.localizedDescription) != true {
                errorMessage = [errorMessage, failure.localizedDescription].compactMap { $0 }.joined(separator: "\n")
            }
            errorCode = failedRun.planCheckpoint?.errorCode ?? failedRun.steps.last(where: { $0.status == .failed })?.errorCode ?? failure.flatMap { DIssue.presentation(for: $0)?.code }
            errorArguments = failedRun.planCheckpoint?.errorArguments ?? failedRun.steps.last(where: { $0.status == .failed })?.errorArguments ?? failure.flatMap { DIssue.presentation(for: $0)?.arguments }
            saveErrorCode = failedRun.planCheckpoint?.saveErrorCode
            saveErrorArguments = failedRun.planCheckpoint?.saveErrorArguments
            setProgress(.init(failedRun.status == .saving || hasPendingSaves ? "failureRecordPending" : "failureRecordSaved"))
        } else if let failure, !(failure is CancellationError) {
            reportIssue(DIssue.presentation(for: failure) ?? DIssue(failure.localizedDescription, code: "workflow.stepStatus.failed"))
            setProgress(.init("failed"))
        }
        if hasPendingSaves, failedRun == nil {
            setProgress(.init("savePending"))
            if errorMessage == nil { reportIssue(DIssue(code: "workflow.status.pendingSave")) }
        } else if failedRun == nil && (failure is CancellationError || (failure == nil && runs.first(where: { $0.id == activeRunID })?.status == .cancelled)) {
            errorMessage = nil
            setProgress(.init("cancelled"))
        }
        await onChange()
    }

    public func cancel() async {
        guard isRunning else { return }
        if let id = activeRunID, let i = runs.firstIndex(where: { $0.id == id }) {
            if [.running, .queued, .cancelling].contains(runs[i].status) { runs[i].status = .cancelling }
            else if activeBatchID == nil { return }
        }
        cancelled = true
        setProgress(.init("cancelling"))
        activeExecutor?.requestStop()
        await services.cancel()
    }
}
