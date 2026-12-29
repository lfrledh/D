import Foundation
import Observation

extension WorkflowController {
    public func containerSnapshot(_ scope: WorkflowContainerScope) throws -> WorkflowContainerSnapshot {
        guard let projectID, let projectInstanceID, !closed, !closing,
              (scope.stageID == nil) != (scope.runID == nil), !scope.path.isEmpty else {
            throw DIssue("Container owner is unavailable.", code: "container.issue.targetChanged")
        }
        let stage = scope.stageID.flatMap { id in batchStages.first { $0.id == id } }
        if scope.stageID != nil && stage == nil { throw DIssue("Container stage is unavailable.", code: "container.issue.targetChanged") }
        let ids = stage?.attempts.map(\.runID) ?? [scope.runID!]
        let captured = try ids.map { id in
            guard let run = runs.first(where: { $0.id == id }) else { throw DIssue("Container run is unavailable.", code: "container.issue.targetChanged") }
            return run
        }
        return .init(projectID: projectID, instanceID: projectInstanceID, scope: scope, stage: stage, runs: captured)
    }

    /// May edit a settled waiting call while a different attempt is collecting.
    /// Draft changes never adopt a value or dispatch work.
    public func editContainerSelection(call: WorkflowCallReference, input: WorkflowValue, selectedIDs: [String]) throws {
        guard !closed, !closing, readOnlyReason == nil, !toolPublicationBusy,
              activeRunID != call.address.runID,
              let ri = runs.firstIndex(where: { $0.id == call.address.runID }),
              var cp = runs[ri].planCheckpoint,
              let ci = cp.records.firstIndex(where: { $0.address == call.address && $0.id == call.stepID }),
              cp.records[ci].step.node.operationID == WorkflowAssetContainer.filterID,
              cp.records[ci].step.status == .waiting, cp.records[ci].step.decision == nil,
              cp.records[ci].step.inputs["input"] == input else { throw DIssue("Container draft target changed.", code: "container.issue.targetChanged") }
        let items = try WorkflowAssetContainer.items(in: input), ids = Set(selectedIDs)
        guard ids.count == selectedIDs.count, ids.isSubset(of: Set(items.filter(\.selectable).map(\.id))) else {
            throw DIssue("Container draft contains unavailable items.", code: "container.issue.selectionUnavailable")
        }
        cp.records[ci].step.containerSelectionDraft = items.filter { ids.contains($0.id) }.map(\.id)
        capture(cp, runIndex: ri)
    }

    /// Save every exact decision and its continuation ledger in one transaction.
    /// The only executor used here is settlement-only; no upstream or downstream runs.
    @discardableResult public func submitContainer(_ expected: WorkflowContainerSnapshot,
        choices: [WorkflowContainerChoice], repetitions: Int = 1,
        seedStrategy: WorkflowBatchSeedStrategy = .fixed, endAll: Bool = false) async throws -> WorkflowContainerSubmission {
        guard !closed, !closing, !isRunning, !isSaving, !hasPendingSaves,
              !toolPublicationBusy, !externalOperationBusy(), readOnlyReason == nil,
              expected.projectID == projectID, expected.instanceID == projectInstanceID,
              (1...64).contains(repetitions) else { throw DIssue("Container cannot submit while work or saving is pending.", code: "container.issue.targetChanged") }
        if let previous = containerSubmissions.first(where: { $0.scope == expected.scope }) {
            guard previous.choices == choices, previous.repetitions == repetitions, previous.seedStrategy == seedStrategy else {
                throw DIssue("This container decision is already committed; start a new run to select differently.", code: "container.issue.alreadyCommitted")
            }
            return previous
        }
        guard try containerSnapshot(expected.scope) == expected, expected.collectionComplete else {
            throw DIssue("Wait for every scheduled attempt to reach its gate or terminal state.", code: "container.issue.targetChanged")
        }
        let calls = expected.calls.filter { $0.step.node.operationID == WorkflowAssetContainer.filterID && $0.step.status == .waiting && $0.step.decision == nil }
        guard !calls.isEmpty, choices.count == calls.count,
              zip(calls, choices).allSatisfy({ $0.address == $1.call.address && $0.id == $1.call.stepID }),
              endAll || choices.contains(where: { !$0.selectedIDs.isEmpty }) else {
            throw DIssue("Selection must identify every exact waiting call; empty selection requires explicit rejection.", code: "container.issue.selectionUnavailable")
        }
        isRunning = true; cancelled = false; defer { isRunning = false }
        let capturedRuns = runs, capturedBatches = batchStages
        var nextRuns = capturedRuns, nextBatches = capturedBatches
        for (call, choice) in zip(calls, choices) {
            guard let input = call.step.inputs["input"] else { throw DIssue("Missing container input.", code: "container.issue.targetChanged") }
            let output = choice.selectedIDs.isEmpty ? nil : try WorkflowAssetContainer.selecting(choice.selectedIDs, from: input)
            if let output { for ref in WorkflowAssetContainer.references(in: output) { try await services.verifyAsset(ref) } }
            guard try containerSnapshot(expected.scope) == expected else { throw DIssue("Container changed during validation.", code: "container.issue.targetChanged") }
            let decision = WorkflowDecision(waitingStepID: call.id, accepted: output != nil,
                selectedItemIDs: choice.selectedIDs, typedOutput: output)
            try WorkflowAssetContainer.validateDecision(decision, step: call.step)
            guard let ri = nextRuns.firstIndex(where: { $0.id == call.address.runID }),
                  var cp = nextRuns[ri].planCheckpoint,
                  let ci = cp.records.firstIndex(where: { $0.id == call.id && $0.address == call.address }) else { throw DIssue("Missing exact container call.", code: "container.issue.targetChanged") }
            cp.records[ci].step.decision = decision
            let settler = WorkflowPlanExecutor(registry: registry,
                executeCall: { _ in throw DIssue("Container settlement cannot execute a node.", code: "container.issue.targetChanged") }, save: { _ in })
            let settled = try await settler.settleWaiting(cp, stepID: call.id)
            nextRuns[ri].planCheckpoint = settled
            nextRuns[ri].steps = settled.records.filter { $0.address.path.count == 1 }.map(\.step)
            nextRuns[ri].status = decision.accepted ? .waiting : .rejected
            if let si = nextBatches.firstIndex(where: { $0.id == expected.scope.stageID }),
               let ai = nextBatches[si].attempts.firstIndex(where: { $0.runID == call.address.runID }) {
                nextBatches[si].attempts[ai].state = decision.accepted ? .waiting : .cancelled
            }
        }
        let parentIDs = choices.filter { !$0.selectedIDs.isEmpty }.map { $0.call.address.runID }
        let nextStage = try appendContainerContinuation(parentIDs: parentIDs, repetitions: repetitions,
            seedStrategy: seedStrategy, runs: &nextRuns, stages: &nextBatches)
        try await beforeContainerDecisionCommit()
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        guard runs == capturedRuns, batchStages == capturedBatches,
              try containerSnapshot(expected.scope) == expected else { throw DIssue("Container or another draft changed before commit; retry without losing either draft.", code: "container.issue.targetChanged") }
        try WorkflowArchiveInspection.validateScopeHistory(nextRuns, tools: tools, registry: registry)
        try WorkflowBatchValidation.validate(nextBatches, runs: nextRuns, registry: registry)
        let submission = WorkflowContainerSubmission(id: UUID(), scope: expected.scope, choices: choices,
            repetitions: repetitions, seedStrategy: seedStrategy, nextStageID: nextStage?.id, createdAt: Date())
        var proposedRequests = collectionRequests
        for run in nextRuns where expected.runs.contains(where: { $0.id == run.id }) {
            appendCollectionEvents(run.planCheckpoint?.records ?? [], previous: runs.first(where: { $0.id == run.id })?.planCheckpoint?.records ?? [],
                                   to: &proposedRequests)
        }
        try await admitRuns(nextRuns, stages: nextBatches, submissions: containerSubmissions + [submission], requests: proposedRequests)
        runs = nextRuns; batchStages = nextBatches; containerSubmissions.append(submission)
        collectionRequests = proposedRequests
        do { try await persist() }
        catch {
            let issue = DIssue(error.localizedDescription, code: "container.issue.decisionSavePending")
            reportIssue(issue); throw issue
        } // Same seeds/IDs remain for save-only recovery.
        await onChange()
        guard !cancelled else { throw CancellationError() }
        return submission
    }

    private func appendContainerContinuation(parentIDs: [UUID], repetitions: Int,
        seedStrategy: WorkflowBatchSeedStrategy, runs nextRuns: inout [WorkflowRun],
        stages nextBatches: inout [WorkflowBatchStage]) throws -> WorkflowBatchStage? {
        guard !parentIDs.isEmpty,
              parentIDs.allSatisfy({ id in nextRuns.first(where: { $0.id == id }).map { (try? WorkflowBatchValidation.acceptedPrefix($0)) != nil } == true }) else { return nil }
        guard Set(parentIDs).count == parentIDs.count, parentIDs.count <= 256 / repetitions,
              nextRuns.count + parentIDs.count * repetitions <= ProjectStorageBudget.workflowRuns else { throw DIssue("Container continuation exceeds the bounded stage size.", code: "workflow.validation.containerStageLimitExceeded") }
        var children: [WorkflowRun] = []
        for id in parentIDs {
            guard let parent = nextRuns.first(where: { $0.id == id }) else { throw DIssue("Missing parent attempt.", code: "workflow.validation.parentAttemptMissing") }
            let cp = try WorkflowBatchValidation.acceptedPrefix(parent)
            let seeds = try WorkflowBatchSeedSchedule.allocate(plan: cp.plan, parent: cp,
                strategy: seedStrategy, count: repetitions, registry: registry, nextSeed: batchSeedSource)
            for index in 0..<repetitions {
                var child = try WorkflowBatchValidation.continuation(of: parent)
                child.planCheckpoint?.batchSeeds = seeds[index]; children.append(child)
            }
        }
        let stage = WorkflowBatchStage(name: "Container continuation", repetitions: repetitions, parentRunIDs: parentIDs,
            attempts: children.enumerated().map { .init(ordinal: $0.offset + 1, runID: $0.element.id) }, seedStrategy: seedStrategy, systemTitle: .continuation)
        nextRuns.append(contentsOf: children); nextBatches.append(stage)
        return stage
    }

    /// Explicitly finish a saved decision after other independent gates were handled.
    /// A retry reuses its dispatch key; it never re-settles or re-randomizes a prefix.
    public func continueContainerSubmission(_ expected: WorkflowContainerSubmission) async throws -> UUID? {
        guard !closed, !closing, !isRunning, !isSaving, !hasPendingSaves, readOnlyReason == nil,
              !externalOperationBusy(), !toolPublicationBusy,
              let index = containerSubmissions.firstIndex(where: { $0.id == expected.id }),
              containerSubmissions[index] == expected else { throw DIssue("Container continuation is stale or saving is pending.", code: "workflow.validation.containerContinuationUnavailable") }
        if let next = expected.nextStageID { return next }
        isRunning = true; cancelled = false; defer { isRunning = false }
        var updatedRuns = runs, updatedStages = batchStages
        let parents = expected.choices.filter { !$0.selectedIDs.isEmpty }.map { $0.call.address.runID }
        guard let stage = try appendContainerContinuation(parentIDs: parents, repetitions: expected.repetitions,
            seedStrategy: expected.seedStrategy, runs: &updatedRuns, stages: &updatedStages) else { return nil }
        try WorkflowArchiveInspection.validateScopeHistory(updatedRuns, tools: tools, registry: registry)
        try WorkflowBatchValidation.validate(updatedStages, runs: updatedRuns, registry: registry)
        var updatedSubmissions = containerSubmissions
        updatedSubmissions[index].nextStageID = stage.id
        try await admitRuns(updatedRuns, stages: updatedStages, submissions: updatedSubmissions)
        runs = updatedRuns; batchStages = updatedStages; containerSubmissions = updatedSubmissions
        try await persist(); await onChange()
        guard !cancelled else { throw CancellationError() }
        return stage.id
    }

    public func retryContainerSaving(_ scope: WorkflowContainerScope) async throws -> WorkflowContainerSubmission {
        guard !closed, !closing, !isRunning, !isSaving, readOnlyReason == nil,
              let submission = containerSubmissions.first(where: { $0.scope == scope }) else { throw DIssue("No container save to recover.", code: "workflow.validation.containerSaveRecoveryMissing") }
        try await persist(); await onChange(); return submission
    }

    public func editHumanDraft(stepID: UUID, value: WorkflowDatum?) {
        guard !closed, !closing, readOnlyReason == nil, !isRunning, !toolPublicationBusy,
              let ri = runs.firstIndex(where: { $0.planCheckpoint?.records.contains { $0.step.id == stepID } == true }),
              let ci = runs[ri].planCheckpoint?.records.firstIndex(where: { $0.step.id == stepID }),
              runs[ri].planCheckpoint?.records[ci].step.status == .waiting,
              runs[ri].planCheckpoint?.records[ci].step.humanTask?.decision == nil else { return }
        do {
            try value?.validate()
            runs[ri].planCheckpoint?.records[ci].step.humanTask?.draft = value
            if let cp = runs[ri].planCheckpoint { capture(cp, runIndex: ri) }
        } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    public func decideHuman(stepID: UUID, value: WorkflowDatum?, reject: Bool = false, expectedTask: WorkflowHumanTask) async {
        guard !closed, !closing, readOnlyReason == nil, !isRunning, !toolPublicationBusy else { return }
        isRunning = true; defer { isRunning = false }
        do {
            guard let ri = runs.firstIndex(where: { $0.planCheckpoint?.records.contains { $0.step.id == stepID } == true }),
                  var cp = runs[ri].planCheckpoint,
                  let ci = cp.records.firstIndex(where: { $0.step.id == stepID }),
                  var human = cp.records[ci].step.humanTask, human.id == stepID, human == expectedTask,
                  cp.records[ci].step.status == .waiting, human.decision == nil, !human.rejected,
                  waitingSnapshotIsCurrent(runs[ri]) else {
                throw DIssue(code: "workflow.issue.waitingPointChanged")
            }
            if !reject {
                guard let value else { throw DIssue(code: "workflow.issue.humanResultRequired") }
                try value.validate(as: human.resultSchema)
                for ref in value.assetReferences { try await services.verifyAsset(ref) }
            }
            guard waitingSnapshotIsCurrent(runs[ri]) else { throw DIssue(code: "workflow.issue.workflowChangedDuringConfirmation") }
            try WorkflowArchiveInspection.validateScopeHistory(runs, tools: tools, registry: registry)
            human.decision = reject ? nil : value; human.rejected = reject
            cp.records[ci].step.humanTask = human
            let executor = WorkflowPlanExecutor(registry: registry, executeCall: { _ in throw DIssue(code: "workflow.issue.humanResultNoDownstream") }, save: { [unowned self] latest in
                self.capture(latest, runIndex: ri); try await self.persist()
            })
            do { let settled = try await executor.settleWaiting(cp, stepID: stepID); capture(settled, runIndex: ri) }
            catch { if let latest = executor.checkpoint { capture(latest, runIndex: ri) }; throw error }
            if reject { setProgress(.init("rejected")) }
            else if human.kind == .approve {
                let waiting = runs[ri].planCheckpoint?.records.contains { $0.step.status == .waiting } == true
                setProgress(.init(waiting ? "judgmentSavedWaiting" : "judgmentSaved"))
            } else { setProgress(.init("resultSaved")) }
        } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    public func callRecords(runID: UUID) -> [WorkflowPlanCallRecord] {
        runs.first { $0.id == runID }?.planCheckpoint?.records ?? []
    }
    private func waitingSnapshotIsCurrent(_ run: WorkflowRun) -> Bool {
        if batchStages.contains(where: { $0.attempts.contains(where: { $0.runID == run.id }) }) {
            return (try? WorkflowArchiveInspection.validateRun(run, tools: tools, registry: registry)) != nil && (try? WorkflowBatchValidation.validateParents(runs, registry: registry)) != nil
        }
        if run.scope?.originCall != nil { return belongsToSelectedWorkflow(run) }
        return rootGraph?.id == run.graph.id && rootGraph?.revision == run.graph.revision
    }
    private func canDecide(_ step: WorkflowStepRun, in run: WorkflowRun) -> Bool {
        if batchStages.contains(where: { $0.attempts.contains(where: { $0.runID == run.id }) }) { return waitingSnapshotIsCurrent(run) }
        if run.scope?.originCall != nil || !run.steps.contains(where: { $0.id == step.id }) { return waitingSnapshotIsCurrent(run) }
        if let scope = run.scope, !scope.historicalInputs.isEmpty {
            // An explicit historical boundary is not the latest upstream value.
            // Keep the selected graph frozen and validate the actual source chain,
            // both before publishing and again after the publication suspension.
            guard let editable = rootGraph,
                  services.freezeModels(in: editable, using: run.planCheckpoint?.modelDefaults) == run.graph else { return false }
            do {
                try WorkflowArchiveInspection.validateRun(run, tools: tools, registry: registry)
                try WorkflowArchiveInspection.validateScopeHistory(runs, tools: tools, registry: registry)
                return true
            } catch { return false }
        }
        return belongsToSelectedWorkflow(run) && !isStale(step, using: run.planCheckpoint?.modelDefaults)
    }
    public func decide(stepID: UUID, accept: Bool, text: String?, candidateID: UUID?, acceptPartial: Bool) async {
        guard !closed, !closing, !isRunning, !toolPublicationBusy, readOnlyReason == nil else { return }
        isRunning = true
        defer { isRunning = false }
        do {
            guard let ri = runs.firstIndex(where: { $0.steps.contains { $0.id == stepID } || $0.planCheckpoint?.records.contains { $0.id == stepID } == true }),
                  let step = runs[ri].planCheckpoint?.records.first(where: { $0.id == stepID })?.step ?? runs[ri].steps.first(where: { $0.id == stepID }) else { throw DIssue(code: "workflow.issue.waitingPointMissing") }
            if step.decision != nil { return } // Idempotent replay never creates a second derived asset.
            guard step.status == .waiting, canDecide(step, in: runs[ri]) else { throw DIssue(code: "workflow.issue.waitingPointExpired") }
            var output: WorkflowAssetReference?
            if accept {
                if registry.operation(step.node.operationID)?.definition.interaction == .textReview {
                    guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          let parent = step.outputs["preview"]?.asset else { throw DIssue(code: "workflow.issue.confirmationTextEmpty") }
                    output = try await services.publishText(text, parents: [parent], context: .init(node: step.node, stepID: step.id, inputs: step.inputs))
                } else {
                    let items = step.outputs["preview"]?.candidates ?? []
                    guard let chosen = items.first(where: { $0.id == candidateID }), let asset = chosen.asset,
                          acceptPartial || items.allSatisfy({ $0.asset != nil }) else { throw DIssue(code: "workflow.issue.successfulCandidateRequired") }
                    try await services.verifyAsset(asset); output = asset
                }
            }
            guard canDecide(step, in: runs[ri]) else {
                throw DIssue(code: "workflow.issue.confirmationInputChanged")
            }
            try WorkflowArchiveInspection.validateScopeHistory(runs, tools: tools, registry: registry)
            // Do not resume downstream here. Confirmation and expensive continuation are separate user actions.
            let decision = WorkflowDecision(waitingStepID: stepID, accepted: accept, selectedCandidateID: candidateID, output: output)
            if var cp = runs[ri].planCheckpoint, let ci = cp.records.firstIndex(where: { $0.step.id == stepID }) {
                cp.records[ci].step.decision = decision
                let executor = WorkflowPlanExecutor(registry: registry, executeCall: { _ in throw DIssue(code: "workflow.issue.decisionNoNodeExecution") }, save: { [unowned self] value in
                    self.capture(value, runIndex: ri); try await self.persist()
                })
                do { let settled = try await executor.settleWaiting(cp, stepID: stepID); capture(settled, runIndex: ri) }
                catch { if let latest = executor.checkpoint { capture(latest, runIndex: ri) }; throw error }
            } else {
                // Historical checkpoint-free wait: retain its established decision format.
                guard let si = runs[ri].steps.firstIndex(where: { $0.id == stepID }) else { throw DIssue(code: "workflow.issue.waitingPointMissing") }
                runs[ri].steps[si].decision = decision
                runs[ri].steps[si].outputs = output.map { ["output": .asset($0)] } ?? [:]
                runs[ri].steps[si].status = accept ? .completed : .rejected
                runs[ri].status = accept ? .waiting : .rejected
                try await persist()
            }
            setProgress(.init(accept ? "decisionSaved" : "rejectedEmpty"))
            await onChange()
        } catch { reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")) }
    }
    /// Persist this exact run without admitting a calculation or accepting a human decision.
    /// A resumed computation still requires the separate explicit resume command.
    public func retryRunSaving(runID: UUID) async {
        guard !closed, !closing, !isRunning, !isSaving, !toolPublicationBusy,
              readOnlyReason == nil, !externalOperationBusy(),
              !batchStages.contains(where: { $0.attempts.contains(where: { $0.runID == runID }) }),
              !runs.contains(where: { $0.batchParent?.runID == runID }),
              let ri = runs.firstIndex(where: { $0.id == runID }),
              runs[ri].status == .saving || persistenceFailed,
              var cp = runs[ri].planCheckpoint else { return }
        isRunning = true; activeRunID = runID
        defer { isRunning = false; activeRunID = nil }
        func pausedIfReady(_ value: WorkflowPlanCheckpoint) -> WorkflowPlanCheckpoint {
            var copy = value
            if copy.state == .running || copy.state == .ready { copy.state = .paused }
            return copy
        }
        let saver = WorkflowPlanExecutor(registry: registry,
            executeCall: { _ in throw DIssue(code: "workflow.issue.saveRecoveryNoComputation") },
            save: { [unowned self] value in
                self.capture(pausedIfReady(value), runIndex: ri)
                try await self.persist()
            })
        do {
            try WorkflowArchiveInspection.validateScopeHistory(runs, tools: tools, registry: registry)
            // A failed terminal write must never be fed to saveOnly's derived-state
            // recovery: every recorded step may already be complete at pause time.
            if pendingPausedStopRunID == runID {
                guard cp.state == .cancelled else { throw DIssue(code: "workflow.issue.pendingStopRecordChanged") }
                try await persist(); pendingPausedStopRunID = nil
                errorMessage = nil; setProgress(.init("cancelled")); await onChange(); return
            }
            for record in cp.records where services.hasPendingPublication(stepID: record.id) {
                guard record.step.status == .saving else {
                    throw DIssue(code: "workflow.issue.humanDecisionPending")
                }
                guard let context = services.retainedPublicationContext(stepID: record.id),
                      context.node == record.step.node, context.inputs == record.step.inputs,
                      context.address == record.address else { throw DIssue(code: "workflow.issue.pendingSaveCallMismatch") }
                do {
                    let outputs = try await services.retryWorkflowPublications(context)
                    cp = try await saver.restorePublication(cp, stepID: record.id, outputs: outputs)
                } catch let failure as WorkflowOutputValidationFailure {
                    cp = try await saver.restorePublicationFailure(cp, stepID: record.id, failure: failure)
                }
            }
            cp = pausedIfReady(try await saver.saveOnly(cp))
            capture(cp, runIndex: ri)
            try await persist()
            for record in cp.records where [.completed, .partial, .failed].contains(record.step.status)
                && !services.hasPendingPublication(stepID: record.id) {
                services.acknowledgePublication(stepID: record.id)
            }
            if cp.state == .failed {
                errorMessage = cp.error; errorCode = cp.errorCode; errorArguments = cp.errorArguments; saveErrorCode = cp.saveErrorCode; saveErrorArguments = cp.saveErrorArguments
                setProgress(.init("failureRecordSaved"))
            } else { errorMessage = nil; setProgress(.init("workflowSaved")) }
            await onChange()
        } catch {
            if let latest = saver.checkpoint {
                capture(pausedIfReady(latest), runIndex: ri)
                errorMessage = latest.error ?? error.localizedDescription
                errorCode = latest.errorCode ?? latest.saveErrorCode
                errorArguments = latest.errorCode == nil ? latest.saveErrorArguments : latest.errorArguments
                saveErrorCode = latest.errorCode == nil ? nil : latest.saveErrorCode
                saveErrorArguments = latest.errorCode == nil ? nil : latest.saveErrorArguments
            } else {
                reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed"))
            }
            setProgress(.init("savePending"))
        }
    }

    /// Paused plans have already drained. Persist the explicit terminal intent;
    /// a save failure retains it for a save-only retry, never a preparingRetry.
    public func stopPausedRun(runID: UUID) async {
        guard !closed, !closing, !isRunning, !isSaving, !hasPendingSaves, !toolPublicationBusy,
              readOnlyReason == nil, !externalOperationBusy(),
              !batchStages.contains(where: { $0.attempts.contains(where: { $0.runID == runID }) }),
              let ri = runs.firstIndex(where: { $0.id == runID }),
              var cp = runs[ri].planCheckpoint, cp.state == .paused else { return }
        isRunning = true; defer { isRunning = false }
        cp.state = .cancelled
        for i in cp.records.indices where cp.records[i].step.status == .running { cp.records[i].step.status = .cancelled }
        capture(cp, runIndex: ri)
        do { try await persist(); pendingPausedStopRunID = nil; errorMessage = nil; setProgress(.init("cancelled")); await onChange() }
        catch { pendingPausedStopRunID = runID; reportIssue(DIssue.presentation(for: error) ?? .init(error.localizedDescription, code: "workflow.stepStatus.failed")); setProgress(.init("savePending")) }
    }

    public func retryableExportStep(in run: WorkflowRun) -> UUID? {
        guard run.status != .saving, run.status != .completed, run.status != .rejected,
              let checkpoint = run.planCheckpoint, checkpoint.exportDirectoryIdentity != nil else { return nil }
        let pending = checkpoint.records.filter {
            $0.step.inputsBound == true && $0.step.outputs.isEmpty && $0.step.status != .completed
                && registry.operation($0.step.node.operationID)?.definition.executionEffect == .externalExport
        }
        return pending.count == 1 ? pending.first?.id : nil
    }
    public func resume(runID: UUID, confirmingExport stepID: UUID? = nil) async {
        guard !runs.contains(where: { $0.batchParent?.runID == runID }) else { reportIssue(DIssue("This run is an adopted prefix. Continue its saved child stage instead.", code: "workflow.batch.issue.continuationExists")); return }
        guard pendingPausedStopRunID == nil else { reportIssue(.init("请先恢复停止状态的保存；没有重新计算。", code: "workflow.controller.recoverStopSave")); return }
        guard !batchStages.contains(where: { $0.attempts.contains(where: { $0.runID == runID }) }) else { reportIssue(.init("批次尝试保留固定结果；请使用继续所选，明确下一阶段次数。", code: "workflow.controller.batchFrozenResults")); return }
        guard !externalOperationBusy() else { reportIssue(.init("请先结束录音或恢复保存，再恢复流程。", code: "workflow.controller.recordingBeforeResume")); return }
        guard !closed, !closing, !isRunning, !toolPublicationBusy, readOnlyReason == nil, let i = runs.firstIndex(where: { $0.id == runID }) else { return }
        if let stepID, retryableExportStep(in: runs[i]) != stepID { return }
        if runs[i].scope?.originCall != nil {
            guard belongsToSelectedWorkflow(runs[i]) else { reportIssue(.init("请在原调用所属流程中恢复。", code: "workflow.controller.resumeOriginalWorkflow")); return }
        } else {
            // A resume belongs to the captured request, even if the app default changed.
            let captured = runs[i].planCheckpoint?.modelDefaults
            let resolved = rootGraph.map { services.freezeModels(in: $0, using: captured) }
            guard runs[i].graph.id == selectedGraphID, let current = resolved,
                  (runs[i].planCheckpoint?.plan.steps.map(\.node) ?? runs[i].steps.map(\.node)).allSatisfy({ node in
                      guard let signature = try? registry.signature(node.id, in: current, tools: tools) else { return false }
                      return signature == (try? registry.signature(node.id, in: runs[i].graph, tools: tools))
                  }) else {
                reportIssue(.init("当前流程已变化；旧运行保留，请运行新的快照。", code: "workflow.controller.changedWorkflowSnapshot")); return
            }
        }
        guard runs[i].status != .rejected && runs[i].status != .completed else { return }
        if runs[i].status != .saving, let checkpoint = runs[i].planCheckpoint,
           checkpoint.records.contains(where: { $0.step.outputs["raw"] != nil && $0.step.languageEnd?.interrupted == true }) {
            // A calculation retry is a new frozen attempt. Save-only recovery still uses
            // the original run/call and never enters this branch.
            guard !hasPendingSaves else { return }
            await repeatPartialRun(runs[i], checkpoint: checkpoint)
            return
        }
        editingOriginalID = editingRootID(for: runs[i]); editingCopies = [:]
        isRunning = true; cancelled = false; batchPauseRequested = false; errorMessage = nil
        defer { editingOriginalID = nil; editingCopies = [:]; isRunning = false; activeRunID = nil; activeExecutor = nil; streamingText = ""; streamingStepID = nil }
        var failure: (any Error)?
        do {
            try WorkflowArchiveInspection.validateScopeHistory(runs, tools: tools, registry: registry)
            let savingFailure = runs[i].status == .saving && runs[i].planCheckpoint?.records.contains {
                $0.address.path.count == 1 && $0.step.status == .failed
            } == true
            // Let the executor retain the failure diagnostics on every save
            // attempt. Saving a failed record must not prepare a calculation retry.
            if persistenceFailed && !savingFailure { try await persist() }
            let resumedCheckpoint = try checkpointForResume(i)
            var proposed = runs
            proposed[i].planCheckpoint = resumedCheckpoint
            proposed[i].steps = resumedCheckpoint.records.filter { $0.address.path.count == 1 }.map(\.step)
            if !savingFailure { try await admitRuns(proposed) }
            runs[i] = proposed[i]
            activeRunID = runID
            try await executePlan(runID: runID, confirmedExportStep: stepID)
        } catch { failure = error }
        await finishExecution(failure)
    }
    private func repeatPartialRun(_ original: WorkflowRun, checkpoint originalCheckpoint: WorkflowPlanCheckpoint) async {
        editingOriginalID = editingRootID(for: original); editingCopies = [:]
        isRunning = true; cancelled = false; batchPauseRequested = false; errorMessage = nil
        defer { editingOriginalID = nil; editingCopies = [:]; isRunning = false; activeRunID = nil; activeExecutor = nil; streamingText = ""; streamingStepID = nil }
        var failure: (any Error)?
        do {
            try WorkflowArchiveInspection.validateScopeHistory(runs, tools: tools, registry: registry)
            var checkpoint = WorkflowPlanCheckpoint(plan: originalCheckpoint.plan, arguments: originalCheckpoint.arguments)
            checkpoint.modelDefaults = originalCheckpoint.modelDefaults
            checkpoint.retainRetryBindings(from: originalCheckpoint, steps: originalCheckpoint.records.map(\.step))
            checkpoint.exportDirectoryIdentity = originalCheckpoint.exportDirectoryIdentity
            checkpoint.externalInputs = originalCheckpoint.externalInputs
            checkpoint.batchSeeds = originalCheckpoint.batchSeeds
            // Persist explicit recomputation before dispatch. A prior successful
            // call with the same inputs must not replace the partial call being retried.
            let repeatedRoots = Set(originalCheckpoint.records.compactMap { record -> UUID? in
                guard record.step.repeatRequested == true || record.step.languageEnd?.interrupted == true,
                      case .node(let id) = record.address.path.first else { return nil }
                return id
            })
            checkpoint.records = checkpoint.plan.steps.filter { repeatedRoots.contains($0.node.id) }.map { planned in
                let address = WorkflowExecutionAddress(runID: checkpoint.runID, path: [.node(planned.node.id)])
                let node = WorkflowBatchSeedLookup(checkpoint.batchSeeds).applying(to: planned.node, at: address)
                var step = WorkflowStepRun(node: node, signature: planned.sourceSignature ?? "")
                step.repeatRequested = true
                return .init(address: address, step: step)
            }
            var next = WorkflowRun(id: checkpoint.runID, graph: original.graph, targetNodeID: original.targetNodeID, status: .running)
            next.scope = original.scope; next.planCheckpoint = checkpoint
            next.steps = checkpoint.records.map(\.step)
            try WorkflowArchiveInspection.validateScopeHistory(runs + [next], tools: tools, registry: registry)
            try await persistNewRun(next); try await executePlan(runID: next.id)
        } catch { failure = error }
        await finishExecution(failure)
    }

    public func retryFailedCandidates(stepID: UUID) async {
        guard !externalOperationBusy() else { reportIssue(.init("请先结束录音或恢复保存，再重试候选。", code: "workflow.controller.recordingBeforeCandidateRetry")); return }
        guard !closed, !closing, !isRunning, !toolPublicationBusy, readOnlyReason == nil,
              let ri = runs.firstIndex(where: { $0.steps.contains { $0.id == stepID } }),
              let si = runs[ri].steps.firstIndex(where: { $0.id == stepID }),
              registry.operation(runs[ri].steps[si].node.operationID)?.definition.modelKind == .image else { return }
        let old = runs[ri].steps[si]
        guard !hasPendingSaves else { reportIssue(.init("请先恢复保存记录或结果，再明确重试计算。", code: "workflow.controller.recoverSaveBeforeRetry")); return }
        guard !isStale(old), old.outputs["output"]?.candidates.contains(where: { $0.asset == nil }) == true else { return }
        editingOriginalID = editingRootID(for: runs[ri]); editingCopies = [:]
        isRunning = true; cancelled = false; batchPauseRequested = false; errorMessage = nil
        defer { editingOriginalID = nil; editingCopies = [:]; isRunning = false; activeRunID = nil; activeExecutor = nil; streamingText = ""; streamingStepID = nil }
        var failure: (any Error)?
        do {
            let frozen = runs[ri].graph

            var replacement = WorkflowStepRun(node: old.node, signature: old.signature, inputs: old.inputs)
            replacement.repeatRequested = true
            replacement.inputsBound = true
            replacement.outputs = old.outputs // Retry set survives save failure, cancellation and cold reopen.
            var retry = WorkflowRun(graph: frozen, targetNodeID: old.node.id, steps: [replacement], status: .running)
            let compiled = try WorkflowPlanCompiler(registry: registry).compile(frozen, tools: tools, target: old.node.id, only: true)
            var checkpoint = WorkflowPlanCheckpoint(runID: retry.id, plan: compiled)
            checkpoint.retainRetryBindings(from: runs[ri].planCheckpoint, steps: [old])
            if old.node.parameters["randomSeed"]?.flag == true {
                // Retry only the failed candidates using this call's already
                // captured seed. This is not authorization to draw another seed.
                guard let seed = old.node.parameters["seed"]?.string,
                      let source = runs[ri].planCheckpoint,
                      let original = source.records.first(where: { $0.step.id == old.id }),
                      WorkflowBatchSeedLookup(source.batchSeeds).applying(
                        to: compiled.steps[0].node, at: original.address) == old.node else {
                    throw DIssue(code: "workflow.issue.batchSeedOperationMismatch")
                }
                checkpoint.batchSeeds = .init(strategy: .fixed,
                    assignments: [.init(path: [.node(old.node.id)], value: seed)], inherited: [], singleRun: true)
                try checkpoint.batchSeeds?.validate(in: checkpoint, registry: registry)
            }
            checkpoint.externalInputs[old.node.id] = old.inputs
            checkpoint.records = [.init(address: .init(runID: retry.id, path: [.node(old.node.id)]), step: replacement)]
            retry.planCheckpoint = checkpoint
            try await persistNewRun(retry)
            try await executePlan(runID: retry.id, force: old.node.id)
            setProgress(.init("candidatesRetried"))
        } catch { failure = error }
        await finishExecution(failure)
    }
}
