import Foundation
import DInference

@MainActor public final class WorkflowPlanExecutor {
    public private(set) var checkpoint: WorkflowPlanCheckpoint?
    /// Presentation observes the interval after resume initialization and before
    /// execution returns; receiving a request outside it would be misleading.
    public var pauseAvailabilityChanged: @MainActor (Bool) -> Void = { _ in }

    private let registry: WorkflowRegistry
    private let executeCall: @MainActor (WorkflowExecutionContext) async throws -> WorkflowOperationResult
    private let save: @MainActor (WorkflowPlanCheckpoint) async throws -> Void
    private let executionRecords: @MainActor (UUID) -> [InferenceExecutionRecord]
    private var pauseRequested = false
    private var stopRequested = false
    private var executing = false
    private var seedLookup = WorkflowBatchSeedLookup(nil)

    public init(
        registry: WorkflowRegistry = .standard,
        executeCall: @escaping @MainActor (WorkflowExecutionContext) async throws -> WorkflowOperationResult,
        save: @escaping @MainActor (WorkflowPlanCheckpoint) async throws -> Void,
        executionRecords: @escaping @MainActor (UUID) -> [InferenceExecutionRecord] = { _ in [] }
    ) {
        self.registry = registry
        self.executeCall = executeCall
        self.save = save
        self.executionRecords = executionRecords
    }

    public func requestPause() { pauseRequested = true }
    public func requestStop() { stopRequested = true }

    /// Persist held results and derive their state without entering executePlan or a Call.
    public func saveOnly(_ supplied: WorkflowPlanCheckpoint) async throws -> WorkflowPlanCheckpoint {
        guard !executing else { throw WorkflowIssue("运行期间不能并发恢复保存。", code: "workflow.issue.concurrentSaveRecovery") }
        checkpoint = supplied
        if supplied.state == .saving { try await retrySavingCheckpoint() }
        else { try await persist() }
        return try currentCheckpoint()
    }

    public func execute(_ supplied: WorkflowPlanCheckpoint) async throws -> WorkflowPlanCheckpoint {
        guard !executing else { throw WorkflowIssue("结构化计划已有一次执行正在进行。", code: "workflow.issue.planAlreadyExecuting") }
        executing = true
        defer { executing = false; pauseAvailabilityChanged(false) }
        if let held = checkpoint, held.state == .saving {
            guard held.runID == supplied.runID else {
                throw WorkflowIssue("另一运行仍有结果等待保存；必须先保存或由所有者明确放弃。", code: "workflow.issue.otherRunPendingSave")
            }
            guard held == supplied else {
                throw WorkflowIssue("收到旧的保存恢复点；请使用 executor.checkpoint 重试保存。", code: "workflow.issue.staleSaveCheckpoint")
            }
            checkpoint = held
            try await retrySavingCheckpoint()
        } else {
            if let held = checkpoint, held.runID == supplied.runID {
                guard held.plan == supplied.plan,
                      held.arguments == supplied.arguments,
                      held.batchSeeds == supplied.batchSeeds,
                      held.externalInputs == supplied.externalInputs else {
                    throw WorkflowIssue("运行开始后的计划、参数和外部输入不可变。", code: "workflow.issue.frozenPlanImmutable")
                }
                try validateResumeCheckpoint(held: held, supplied: supplied)
            }
            checkpoint = supplied
            if supplied.state == .saving { try await retrySavingCheckpoint() }
        }

        pauseRequested = false
        stopRequested = false
        pauseAvailabilityChanged(true)
        try validateCheckpoint()
        seedLookup = WorkflowBatchSeedLookup(checkpoint?.batchSeeds)
        try validateExternalInputs()
        try validateSubmittedWaitingDecisions()
        guard var value = checkpoint else { throw WorkflowIssue("计划恢复点不存在。", code: "workflow.issue.planCheckpointMissing") }
        if value.state == .completed || value.state == .cancelled || value.state == .failed { return value }
        value.state = .running
        value.error = nil
        checkpoint = value
        try await persist()

        do {
            let base = WorkflowExecutionAddress(runID: value.runID)
            let outputs = try await executePlan(value.plan, arguments: value.arguments, base: base, allowExtraArguments: false)
            guard var completed = checkpoint else { throw WorkflowIssue("计划恢复点不存在。", code: "workflow.issue.planCheckpointMissing") }
            completed.outputs = outputs
            completed.state = .completed
            completed.error = nil
            checkpoint = completed
            try await persist()
            return try currentCheckpoint()
        } catch PlanSuspension.waiting {
            return try currentCheckpoint()
        } catch PlanSuspension.paused {
            return try currentCheckpoint()
        } catch PlanSuspension.stopped {
            return try currentCheckpoint()
        } catch is CancellationError {
            if checkpoint?.state == .saving { throw CancellationError() }
            if var cancelled = checkpoint {
                cancelled.state = .cancelled
                cancelled.error = nil
                checkpoint = cancelled
                try await persist()
            }
            return try currentCheckpoint()
        } catch {
            if checkpoint?.state == .saving { throw error }
            if var failed = checkpoint {
                failed.state = failed.records.contains(where: { $0.step.status == .waiting }) ? .waiting : .failed
                failed.error = error.localizedDescription; failed.errorCode = WorkflowIssue.presentation(for: error)?.code; failed.errorArguments = WorkflowIssue.presentation(for: error)?.arguments
                checkpoint = failed
                try await persist()
            }
            throw error
        }
    }

    /// Settle exactly one explicit human decision, never continue another step.
    public func settleWaiting(_ supplied: WorkflowPlanCheckpoint, stepID: UUID) async throws -> WorkflowPlanCheckpoint {
        guard !executing else { throw WorkflowIssue("运行中不能提交另一等待决定。", code: "workflow.issue.waitingDecisionWhileRunning") }
        checkpoint = supplied
        try validateCheckpoint(); try validateSubmittedWaitingDecisions()
        guard let record = supplied.records.first(where: { $0.step.id == stepID }), record.step.status == .waiting else { throw WorkflowIssue("等待点不存在。", code: "workflow.issue.waitingPointMissing") }
        guard let planned = plannedStep(supplied.plan, path: record.address.path[...]) else { throw WorkflowIssue("等待地址不属于计划。", code: "workflow.issue.waitingAddressMismatch") }
        do { _ = try await resumeWaiting(at: record.address, planned: planned) }
        catch PlanSuspension.stopped { }
        catch PlanSuspension.waiting { }
        return try currentCheckpoint()
    }

    private func plannedStep(_ plan: WorkflowPlan, path: ArraySlice<WorkflowAddressComponent>) -> WorkflowPlannedStep? {
        guard case .node(let id) = path.first, let step = plan.steps.first(where: { $0.id == id }) else { return nil }
        if path.count == 1 { return step }
        let rest = path.dropFirst()
        switch (step.kind, rest.first) {
        case (.branch(_, let yes, let no), .branch(let value)): return plannedStep(value ? yes : no, path: rest.dropFirst())
        case (.map(let body, _), .item): return plannedStep(body, path: rest.dropFirst())
        case (.loop(let body, _, _, _), .iteration): return plannedStep(body, path: rest.dropFirst())
        case (.invoke(let reference, let body), .tool(let selected)) where reference == selected: return plannedStep(body, path: rest.dropFirst())
        default: return nil
        }
    }

    /// Admit already-produced outputs into one existing Call without traversing downstream.
    public func restorePublication(_ supplied: WorkflowPlanCheckpoint, stepID: UUID,
                                   outputs: [String: WorkflowValue]) async throws -> WorkflowPlanCheckpoint {
        guard !executing, let record = supplied.records.first(where: { $0.id == stepID }),
              record.step.status == .saving, record.step.node.control == nil,
              let planned = plannedStep(supplied.plan, path: record.address.path[...]) else { throw WorkflowIssue("待保存调用不可恢复。", code: "workflow.issue.pendingCallNotRecoverable") }
        checkpoint = supplied
        try validateCheckpoint()
        _ = try await finish(planned, outputs: outputs, address: record.address)
        var result = try currentCheckpoint()
        result.state = derivedState(result)
        if result.state == .completed {
            result.outputs = try collectOutputs(result.plan, base: .init(runID: result.runID))
        }
        if result.state == .running { result.state = .ready }
        result.error = derivedError(result, state: result.state)
        if result.error != nil {
            let cause = result.records.last(where: { $0.step.error != nil })?.step
            result.errorCode = cause?.errorCode; result.errorArguments = cause?.errorArguments
        }
        checkpoint = result; try await persist()
        return try currentCheckpoint()
    }

    /// A published raw result that failed validation is a failed call, never a new inference request.
    func restorePublicationFailure(_ supplied: WorkflowPlanCheckpoint, stepID: UUID,
                                   failure: WorkflowOutputValidationFailure) async throws -> WorkflowPlanCheckpoint {
        guard !executing, let record = supplied.records.first(where: { $0.id == stepID }), record.step.status == .saving else {
            throw WorkflowIssue("待保存失败不属于原调用。", code: "workflow.issue.pendingFailureCallMismatch")
        }
        checkpoint = supplied; try validateCheckpoint()
        try updateRecord(at: record.address) {
            $0.step.status = failure.stopped ? .cancelled : .failed; $0.step.error = failure.localizedDescription; $0.step.languageEnd = failure.end; $0.step.errorCode = failure.end.noticeKey()
            $0.step.outputs["raw"] = .asset(failure.raw)
        }
        // Preserve the leaf's exact raw asset; enclosing unfinished controls settle as failed.
        for ancestor in supplied.records where ancestor.step.node.control != nil &&
            ancestor.address.path.count < record.address.path.count && record.address.path.starts(with: ancestor.address.path) {
            try updateRecord(at: ancestor.address) { $0.step.status = failure.stopped ? .cancelled : .failed; $0.step.error = failure.localizedDescription; $0.step.languageEnd = failure.end; $0.step.errorCode = failure.end.noticeKey() }
        }
        checkpoint?.state = failure.stopped ? .cancelled : .failed; checkpoint?.error = failure.localizedDescription; checkpoint?.errorCode = failure.end.noticeKey()
        try await persist()
        return try currentCheckpoint()
    }

    /// Called only by the current Call's owner; keeps partial candidate evidence durable.
    public func updateCandidates(stepID: UUID, candidates: [WorkflowCandidate]) async throws {
        guard executing, let index = checkpoint?.records.firstIndex(where: { $0.step.id == stepID }),
              checkpoint.map({ WorkflowModelRoutes.isImage($0.records[index].step.node.operationID) }) == true else { throw WorkflowIssue("候选进度不属于当前图像调用。", code: "workflow.issue.candidateProgressOwnerMismatch") }
        checkpoint?.records[index].step.outputs["output"] = .collection(candidates)
        let records = (checkpoint?.records[index].step.executionRecords ?? []).mergingExecutionRecords(executionRecords(stepID))
        if !records.isEmpty { checkpoint?.records[index].step.executionRecords = records }
        try await persist()
    }

    /// An explicit retry reuses bound inputs and successful candidates; rejection is never revived.
    public static func preparingRetry(_ supplied: WorkflowPlanCheckpoint) throws -> WorkflowPlanCheckpoint {
        guard !supplied.records.contains(where: { $0.step.status == .rejected || $0.step.humanTask?.rejected == true || $0.step.decision?.accepted == false }) else {
            throw WorkflowIssue("人工拒绝的运行不能恢复。", code: "workflow.issue.rejectedRunNotRecoverable")
        }
        var result = supplied
        if result.state == .saving { return result }
        // A settled control owns its complete trace, including failures it explicitly
        // collected. Retrying a later step must not rewrite that historical evidence.
        let settled = result.records.filter { [.completed, .partial].contains($0.step.status) }.map(\.address.path)
        for i in result.records.indices where [.failed, .cancelled, .interrupted, .cancelling, .running].contains(result.records[i].step.status) {
            let path = result.records[i].address.path
            if settled.contains(where: { $0.count < path.count && path.starts(with: $0) }) { continue }
            if result.records[i].step.node.operationID == "d.text.rewrite",
               result.records[i].step.languageEnd?.interrupted == true,
               result.records[i].step.outputs["raw"] != nil {
                result.records[i].step.outputs.removeValue(forKey: "raw")
                result.records[i].step.languageEnd = nil
                result.records[i].step.errorCode = nil
                result.records[i].step.errorArguments = nil
            }
            result.records[i].step.status = .queued
            result.records[i].step.error = nil
            result.records[i].loopExit = nil
        }
        if result.state != .completed { result.state = .ready; result.error = nil }
        return result
    }

    private func executePlan(
        _ plan: WorkflowPlan,
        arguments: [String: WorkflowDatum],
        base: WorkflowExecutionAddress,
        allowExtraArguments: Bool
    ) async throws -> [String: WorkflowValue] {
        try validateArguments(arguments, plan: plan, base: base, allowExtra: allowExtraArguments)
        for step in plan.steps {
            try await honorRequests()
            _ = try await executeStep(step, plan: plan, arguments: arguments, base: base)
        }
        return try collectOutputs(plan, base: base)
    }

    private func executeStep(
        _ planned: WorkflowPlannedStep,
        plan: WorkflowPlan,
        arguments: [String: WorkflowDatum],
        base: WorkflowExecutionAddress
    ) async throws -> [String: WorkflowValue] {
        let address = base.appending(.node(planned.node.id))
        if let record = record(at: address) {
            switch record.step.status {
            case .completed, .partial:
                try validateOutputs(record.step.outputs, for: planned)
                return record.step.outputs
            case .waiting:
                return try await resumeWaiting(at: address, planned: planned)
            case .failed, .cancelled, .rejected, .interrupted:
                throw WorkflowIssue(record.step.error ?? "已有步骤没有成功完成。", nodeID: planned.node.id, code: record.step.errorCode ?? "workflow.issue.existingStepIncomplete", arguments: record.step.errorArguments ?? [:])
            default:
                break
            }
        }

        let argumentNode = try nodeForArguments(planned.node, arguments: arguments, interface: plan.interface)
        let runtimeNode = seedLookup.applying(to: argumentNode, at: address)
        if record(at: address) == nil {
            let signature = planned.sourceSignature ?? "\(plan.graphID.uuidString.lowercased()):\(plan.graphRevision.uuidString.lowercased())"
            let run = WorkflowStepRun(node: runtimeNode, signature: signature)
            appendRecord(.init(address: address, step: run))
            try await persist()
        }

        do {
            let inputs: [String: WorkflowValue]
            // The binding is persisted before a new external effect can run.
            // On resume a bound step may already have published without a receipt.
            let previous = record(at: address)?.step
            let recovering = previous?.inputsBound == true || previous?.inputs.isEmpty == false
            if previous?.inputsBound == true {
                inputs = record(at: address)?.step.inputs ?? [:]
            } else {
                inputs = try bindInputs(for: planned, runtimeNode: runtimeNode, plan: plan, base: base)
                try updateRecord(at: address) { record in
                    record.step.node = runtimeNode
                    record.step.inputs = inputs
                    record.step.inputsBound = true
                    record.step.status = .running
                }
                try await persist()
            }
            do {
                try await honorRequests()
            } catch PlanSuspension.stopped {
                if case .loop = planned.kind {
                    try updateRecord(at: address) { record in
                        record.loopExit = .cancelled
                        record.step.status = .cancelled
                    }
                    try await persist()
                }
                throw PlanSuspension.stopped
            }

            switch planned.kind {
            case .call:
                return try await executeCallStep(planned, node: runtimeNode, inputs: inputs, address: address, graphID: plan.graphID, recovering: recovering)
            case .branch(let predicate, let thenPlan, let otherwisePlan):
                let input = try requiredDatum(inputs["input"], node: runtimeNode, port: "input")
                let selected = try predicate.matches(input)
                let childArguments: [String: WorkflowDatum]
                if case .record(_, let fields) = input { childArguments = fields }
                else { childArguments = ["input": input] }
                let child = selected ? thenPlan : otherwisePlan
                let result = try await executePlan(
                    child,
                    arguments: childArguments,
                    base: address.appending(.branch(selected)),
                    allowExtraArguments: true
                )
                let definition = try bodyOutput(child.interface, purpose: "Branch")
                guard let output = result[definition.name] else {
                    throw WorkflowIssue("Branch 子图没有返回约定输出。", nodeID: runtimeNode.id, code: "workflow.validation.branchExpectedOutputMissing")
                }
                return try await finish(planned, outputs: ["output": output], address: address)
            case .map(let body, let continueOnFailure):
                let outputs = try await executeMap(
                    planned, body: body, continueOnFailure: continueOnFailure,
                    inputs: inputs, address: address
                )
                return try await finish(planned, outputs: outputs, address: address)
            case .loop(let body, let stateSchema, let maximumIterations, let until):
                let outputs = try await executeLoop(
                    planned, body: body, stateSchema: stateSchema,
                    maximumIterations: maximumIterations, until: until,
                    inputs: inputs, address: address
                )
                return try await finish(planned, outputs: outputs, address: address)
            case .invoke(let reference, let body):
                var childArguments: [String: WorkflowDatum] = [:]
                for field in body.interface.inputs {
                    guard let value = inputs[field.name]?.datum else {
                        if field.required {
                            throw WorkflowIssue(
                                "Invoke 缺少必填输入；地址 \(describe(address))。",
                                nodeID: runtimeNode.id, port: field.name
                            , code: "workflow.validation.invokeRequiredInputAtAddress", arguments: ["address": String(describing: describe(address))])
                        }
                        continue
                    }
                    try value.validate(as: field.type)
                    childArguments[field.name] = value
                }
                let outputs = try await executePlan(
                    body,
                    arguments: childArguments,
                    base: address.appending(.tool(reference)),
                    allowExtraArguments: false
                )
                return try await finish(planned, outputs: outputs, address: address)
            }
        } catch let suspension as PlanSuspension {
            throw suspension
        } catch is CancellationError {
            try updateRecord(at: address) { record in record.step.status = .cancelled }
            try await persist()
            throw CancellationError()
        } catch let failure as WorkflowImageHistoryFailure {
            // Candidate persistence may already have set the checkpoint to
            // saving. Still settle this call and its enclosing control records.
            try recordImageFailure(failure, at: address)
            throw failure
        } catch let error as WorkflowSaveFailure {
            if checkpoint?.state == .saving { throw error }
            // The service retains computed bytes; retry this same call only to publish them.
            try updateRecord(at: address) { record in
                record.step.status = .saving; record.step.languageEnd = error.languageEnd; record.step.error = error.localizedDescription; record.step.errorCode = "workflow.status.pendingSave"
            }
            if var value = checkpoint { value.state = .saving; value.error = error.localizedDescription; value.errorCode = "workflow.status.pendingSave"; checkpoint = value }
            try await persist()
            throw error
        } catch {
            if checkpoint?.state == .saving { throw error }
            if checkpoint?.records.contains(where: { $0.step.status == .waiting }) == true { throw error }
            try updateRecord(at: address) { record in
                record.step.status = .failed
                record.step.error = error.localizedDescription; record.step.errorCode = WorkflowIssue.presentation(for: error)?.code; record.step.errorArguments = WorkflowIssue.presentation(for: error)?.arguments
                if let failure = error as? WorkflowOutputValidationFailure {
                    if case .call = planned.kind { record.step.outputs["raw"] = .asset(failure.raw) }
                    record.step.languageEnd = failure.end; record.step.errorCode = failure.end.noticeKey()
                    if failure.stopped { record.step.status = .cancelled }
                }
            }
            do { try await persist() }
            catch let saveError {
                if let combined = WorkflowImageHistoryFailure(failure: error, saving: saveError) {
                    try recordImageFailure(combined, at: address)
                    throw combined
                }
                throw saveError
            }
            if let failure = error as? WorkflowOutputValidationFailure, failure.stopped { throw CancellationError() }
            throw error
        }
    }

    private func recordImageFailure(_ failure: WorkflowImageHistoryFailure, at address: WorkflowExecutionAddress) throws {
        try updateRecord(at: address) { record in
            record.step.status = .failed
            record.step.error = failure.failure.localizedDescription
            record.step.errorCode = WorkflowIssue.presentation(for: failure.failure)?.code
            record.step.errorArguments = WorkflowIssue.presentation(for: failure.failure)?.arguments
        }
        checkpoint?.state = .saving
        checkpoint?.error = failure.localizedDescription
        checkpoint?.errorCode = WorkflowIssue.presentation(for: failure.failure)?.code
        checkpoint?.errorArguments = WorkflowIssue.presentation(for: failure.failure)?.arguments
        checkpoint?.saveErrorCode = failure.saveIssue.code ?? "workflow.status.pendingSave"
        checkpoint?.saveErrorArguments = failure.saveIssue.arguments
    }

    private func executeCallStep(
        _ planned: WorkflowPlannedStep,
        node: WorkflowNode,
        inputs: [String: WorkflowValue],
        address: WorkflowExecutionAddress,
        graphID: UUID, recovering: Bool
    ) async throws -> [String: WorkflowValue] {
        guard let current = record(at: address) else { throw WorkflowIssue("调用记录不存在。", nodeID: node.id, code: "workflow.validation.callRecordMissing") }
        let context = WorkflowExecutionContext(
            node: node,
            stepID: current.step.id,
            inputs: inputs,
            retryCandidates: current.step.outputs["output"]?.candidates,
            address: address, graphID: graphID, recoveringBoundStep: recovering
        )
        let result: WorkflowOperationResult
        do { result = try await executeCall(context) }
        catch {
            let records = executionRecords(context.stepID)
            if !records.isEmpty { try updateRecord(at: address) { $0.step.executionRecords = ($0.step.executionRecords ?? []).mergingExecutionRecords(records) } }
            throw error
        }
        let records = executionRecords(context.stepID)
        if !records.isEmpty { try updateRecord(at: address) { $0.step.executionRecords = ($0.step.executionRecords ?? []).mergingExecutionRecords(records) } }
        switch result {
        case .outputs(let outputs):
            return try await finish(planned, outputs: outputs, address: address)
        case .reviewText(let reference):
            try updateRecord(at: address) { record in
                record.step.outputs = ["preview": .asset(reference)]
                record.step.status = .waiting
            }
            try await wait()
        case .choose(let candidates):
            try updateRecord(at: address) { record in
                record.step.outputs = ["preview": .collection(candidates)]
                record.step.status = .waiting
            }
            try await wait()
        case .reviewValue(let value):
            guard node.operationID == WorkflowAssetContainer.filterID, inputs["input"] == value else {
                throw WorkflowIssue("Container preview is not its frozen input.", code: "workflow.validation.containerFrozenPreviewMismatch")
            }
            try updateRecord(at: address) { record in
                record.step.outputs = ["preview": value]
                record.step.status = .waiting
            }
            try await wait()
        case .humanTask(let task):
            guard task.id == current.step.id else {
                throw WorkflowIssue("人工任务身份必须等于本次实际 stepID。", nodeID: node.id, code: "workflow.validation.humanTaskActualStepRequired")
            }
            try validateDataSchema(task.resultSchema, path: "humanTask.resultSchema")
            try task.materials.validate()
            try updateRecord(at: address) { record in
                record.step.humanTask = task
                record.step.status = .waiting
            }
            try await wait()
        }
    }

    private func resumeWaiting(
        at address: WorkflowExecutionAddress,
        planned: WorkflowPlannedStep
    ) async throws -> [String: WorkflowValue] {
        guard let current = record(at: address) else { throw WorkflowIssue("等待记录不存在。", code: "workflow.issue.waitingRecordMissing") }
        if let task = current.step.humanTask {
            if task.rejected {
                let reason = "Human task rejected: \(task.id.uuidString)"
                try updateRecord(at: address) { record in
                    record.step.status = .cancelled
                    record.step.error = reason
                    record.step.errorCode = "workflow.human.ended"
                    record.step.humanTask = task
                }
                try await cancelPlan(reason: reason)
            }
            guard let decision = task.decision else { try await wait() }
            try decision.validate(as: task.resultSchema)
            let outputs: [String: WorkflowValue] = ["output": .data(decision)]
            try validateOutputs(outputs, for: planned)
            try updateRecord(at: address) { record in
                record.step.outputs = outputs
                record.step.status = .completed
                record.step.error = nil
                record.step.humanTask = task
            }
            try await persist()
            try await honorRequests()
            return outputs
        }

        guard let decision = current.step.decision else { try await wait() }
        if current.step.node.operationID == WorkflowAssetContainer.filterID {
            try WorkflowAssetContainer.validateDecision(decision, step: current.step)
            guard decision.accepted, let value = decision.typedOutput else {
                try updateRecord(at: address) { record in record.step.status = .rejected }
                try await cancelPlan(reason: "Container branch rejected")
            }
            let outputs = ["output": value]
            try validateOutputs(outputs, for: planned)
            try updateRecord(at: address) { record in
                record.step.outputs = outputs; record.step.status = .completed; record.step.error = nil
            }
            try await persist(); try await honorRequests()
            return outputs
        }
        guard decision.accepted, let output = decision.output else {
            try updateRecord(at: address) { record in
                record.step.status = .rejected
                record.step.error = "Workflow decision rejected: \(decision.id.uuidString)"
            }
            try await cancelPlan(reason: "Workflow decision rejected: \(decision.id.uuidString)")
        }
        let outputs: [String: WorkflowValue] = ["output": .asset(output)]
        try validateOutputs(outputs, for: planned)
        try updateRecord(at: address) { record in
            record.step.outputs = outputs
            record.step.status = .completed
            record.step.error = nil
        }
        try await persist()
        try await honorRequests()
        return outputs
    }

    private func executeMap(
        _ planned: WorkflowPlannedStep,
        body: WorkflowPlan,
        continueOnFailure: Bool,
        inputs: [String: WorkflowValue],
        address: WorkflowExecutionAddress
    ) async throws -> [String: WorkflowValue] {
        let input = try requiredDatum(inputs["input"], node: planned.node, port: "input")
        guard case .list(_, let items) = input else {
            throw WorkflowIssue("Map input 必须是列表。", nodeID: planned.node.id, port: "input", code: "workflow.validation.mapInputRequiresList")
        }
        guard items.count <= 4_096 else { throw WorkflowIssue("Map 输入超过 4096 项。", nodeID: planned.node.id, code: "workflow.validation.mapInputLimit") }
        let shared = try sharedFields(inputs["shared"], node: planned.node)
        let outputDefinition = try bodyOutput(body.interface, purpose: "Map")
        var results: [WorkflowDataItem] = []
        results.reserveCapacity(items.count)

        for (offset, item) in items.enumerated() {
            try await honorRequests()
            let reserved: [String: WorkflowDatum] = [
                "item": item.value,
                "value": item.value,
                "index": .number(Double(offset + 1), unit: nil),
            ]
            guard Set(shared.keys).isDisjoint(with: reserved.keys) else {
                throw WorkflowIssue("Map shared 字段与 item/value/index 冲突。", nodeID: planned.node.id, code: "workflow.validation.mapSharedFieldConflict")
            }
            let arguments = shared.merging(reserved) { current, _ in current }
            do {
                let outputs = try await executePlan(
                    body,
                    arguments: arguments,
                    base: address.appending(.item(item.id)),
                    allowExtraArguments: true
                )
                guard let value = outputs[outputDefinition.name]?.datum else {
                    throw WorkflowIssue("Map body 没有返回可验证的数据：\(outputDefinition.name)。", code: "workflow.issue.mapOutputInvalid", arguments: ["name": String(describing: outputDefinition.name)])
                }
                try value.validate(as: outputDefinition.schema)
                let result = WorkflowDataResult(status: .success, expected: outputDefinition.schema, value: value)
                results.append(.init(id: item.id, value: .result(result)))
            } catch let suspension as PlanSuspension {
                throw suspension
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if checkpoint?.state == .saving { throw error }
                if checkpoint?.records.contains(where: { $0.step.status == .waiting }) == true { throw error }
                let result = WorkflowDataResult(
                    status: .failed,
                    expected: outputDefinition.schema,
                    issues: [error.localizedDescription], issueCodes: [WorkflowIssue.presentation(for: error)?.code], issueArguments: [WorkflowIssue.presentation(for: error)?.arguments ?? [:]]
                )
                results.append(.init(id: item.id, value: .result(result)))
                try await saveMapProgress(results, schema: outputDefinition.schema, address: address)
                if !continueOnFailure { throw error }
                continue
            }
            try await saveMapProgress(results, schema: outputDefinition.schema, address: address)
        }
        let list = WorkflowDatum.list(element: .result(outputDefinition.schema), items: results)
        try list.validate()
        return ["output": .data(list)]
    }

    private func saveMapProgress(
        _ items: [WorkflowDataItem], schema: WorkflowDataSchema, address: WorkflowExecutionAddress
    ) async throws {
        let value = WorkflowDatum.list(element: .result(schema), items: items)
        try updateRecord(at: address) { record in record.step.outputs = ["output": .data(value)] }
        try await persist()
    }

    private func executeLoop(
        _ planned: WorkflowPlannedStep,
        body: WorkflowPlan,
        stateSchema: WorkflowDataSchema,
        maximumIterations: Int,
        until: WorkflowDataRule,
        inputs: [String: WorkflowValue],
        address: WorkflowExecutionAddress
    ) async throws -> [String: WorkflowValue] {
        var state = try requiredDatum(inputs["input"], node: planned.node, port: "input")
        try state.validate(as: stateSchema)
        let shared = try sharedFields(inputs["shared"], node: planned.node)
        guard shared["state"] == nil, shared["iteration"] == nil else {
            throw WorkflowIssue("Loop shared 不能覆盖 state/iteration。", nodeID: planned.node.id, code: "workflow.validation.loopSharedFieldConflict")
        }
        let outputDefinition = try loopBodyOutput(body.interface)
        let exitChoices = ["conditionMet", "iterationLimit", "failed", "cancelled"]

        do {
            for iteration in 1...maximumIterations {
                try await honorRequests()
                if try until.matches(state) {
                    try setLoopExit(.conditionMet, at: address)
                    return [
                        "output": .data(state),
                        "exitReason": .data(.enumeration("conditionMet", choices: exitChoices)),
                    ]
                }
                let arguments = shared.merging(["state": state, "iteration": .number(Double(iteration), unit: nil)]) { current, _ in current }
                let outputs = try await executePlan(
                    body,
                    arguments: arguments,
                    base: address.appending(.iteration(iteration)),
                    allowExtraArguments: true
                )
                guard let next = outputs[outputDefinition.name]?.datum else {
                    throw WorkflowIssue("Loop body 没有返回 state。", nodeID: planned.node.id, code: "workflow.validation.loopStateMissing")
                }
                try next.validate(as: stateSchema)
                state = next
                try updateRecord(at: address) { record in record.step.outputs = ["output": .data(state)] }
                try await persist()
            }
            try await honorRequests()
            if try until.matches(state) {
                try setLoopExit(.conditionMet, at: address)
                return [
                    "output": .data(state),
                    "exitReason": .data(.enumeration("conditionMet", choices: exitChoices)),
                ]
            }
            try setLoopExit(.iterationLimit, at: address)
            return [
                "output": .data(state),
                "exitReason": .data(.enumeration("iterationLimit", choices: exitChoices)),
            ]
        } catch PlanSuspension.stopped {
            try updateRecord(at: address) { record in
                record.loopExit = .cancelled
                record.step.status = .cancelled
            }
            try await persist()
            throw PlanSuspension.stopped
        } catch let suspension as PlanSuspension {
            throw suspension
        } catch is CancellationError {
            try updateRecord(at: address) { record in
                record.loopExit = .cancelled
                record.step.status = .cancelled
            }
            try await persist()
            throw CancellationError()
        } catch {
            if checkpoint?.state == .saving { throw error }
            if checkpoint?.records.contains(where: { $0.step.status == .waiting }) == true { throw error }
            try setLoopExit(.failed, at: address)
            try await persist()
            throw error
        }
    }

    private func finish(
        _ planned: WorkflowPlannedStep,
        outputs: [String: WorkflowValue],
        address: WorkflowExecutionAddress
    ) async throws -> [String: WorkflowValue] {
        try validateOutputs(outputs, for: planned)
        let partial = outputs.values.contains { value in
            guard case .collection(let candidates) = value else { return false }
            return candidates.contains { $0.asset == nil }
        }
        try updateRecord(at: address) { record in
            record.step.outputs = outputs
            record.step.status = partial ? .partial : .completed
            record.step.error = nil
        }
        try await persist()
        try await honorRequests()
        return outputs
    }

    private func validateOutputs(_ outputs: [String: WorkflowValue], for step: WorkflowPlannedStep) throws {
        let ports = try outputPorts(for: step)
        for key in outputs.keys where ports[key] == nil {
            throw WorkflowIssue("调用返回未知输出。", nodeID: step.node.id, port: key, code: "workflow.validation.callReturnedUnknownOutput")
        }
        for (name, port) in ports where port.required && outputs[name] == nil {
            throw WorkflowIssue("调用缺少必需输出。", nodeID: step.node.id, port: name, code: "workflow.validation.callMissingOutput")
        }
        for (name, value) in outputs {
            guard let port = ports[name], port.kinds.contains(value.kind) else {
                throw WorkflowIssue("调用输出类型不兼容。", nodeID: step.node.id, port: name, code: "workflow.validation.callOutputTypeInvalid")
            }
            if case .data(let datum) = value {
                try datum.validate()
                if step.node.operationID == "d.value.field", name == "output",
                   let schema = step.node.dataConfiguration?.schema {
                    try datum.validate(as: schema)
                }
                if let schema = port.schema { try datum.validate(as: schema) }
            }
        }
    }

    private func bindInputs(
        for step: WorkflowPlannedStep,
        runtimeNode: WorkflowNode,
        plan: WorkflowPlan,
        base: WorkflowExecutionAddress
    ) throws -> [String: WorkflowValue] {
        let ports = try inputPorts(for: step)
        let plannedNodeIDs = Set(plan.steps.map { $0.node.id })
        // External inputs belong to this run's root boundary. Graph-local UUIDs
        // may repeat inside tools; their inputs come from that concrete body call.
        let external = base.path.isEmpty ? (checkpoint?.externalInputs[runtimeNode.id] ?? [:]) : [:]
        var result: [String: WorkflowValue] = [:]

        for input in step.inputs {
            if plannedNodeIDs.contains(input.sourceNode) {
                guard external[input.port] == nil else {
                    throw WorkflowIssue("已规划连接与 externalInputs 同时绑定同一端口。", nodeID: runtimeNode.id, port: input.port, code: "workflow.validation.plannedExternalInputConflict")
                }
                let sourceAddress = base.appending(.node(input.sourceNode))
                guard let source = record(at: sourceAddress), [.completed, .partial].contains(source.step.status),
                      let value = source.step.outputs[input.sourcePort] else {
                    throw WorkflowIssue(
                        "已规划的上游输出尚未完成；地址 \(describe(base.appending(.node(runtimeNode.id))))。",
                        nodeID: runtimeNode.id, port: input.port
                    , code: "workflow.validation.plannedUpstreamIncomplete", arguments: ["address": String(describing: describe(base.appending(.node(runtimeNode.id))))])
                }
                result[input.port] = value
            } else {
                guard let value = external[input.port] else {
                    throw WorkflowIssue(
                        "计划边界外的输入必须由 externalInputs 明确提供；地址 \(describe(base.appending(.node(runtimeNode.id))))。",
                        nodeID: runtimeNode.id, port: input.port
                    , code: "workflow.validation.boundaryExplicitInputRequired", arguments: ["address": String(describing: describe(base.appending(.node(runtimeNode.id))))])
                }
                result[input.port] = value
            }
        }
        for (name, value) in external where result[name] == nil { result[name] = value }
        try validatePortValues(
            result, ports: ports, nodeID: runtimeNode.id, requireAll: true,
            address: base.appending(.node(runtimeNode.id))
        )
        return result
    }

    private func validateExternalInputs() throws {
        guard let checkpoint else { throw WorkflowIssue("计划恢复点不存在。", code: "workflow.issue.planCheckpointMissing") }
        let steps = Dictionary(uniqueKeysWithValues: checkpoint.plan.steps.map { ($0.node.id, $0) })
        let selected = Set(steps.keys)
        for (nodeID, values) in checkpoint.externalInputs {
            guard let step = steps[nodeID] else { throw WorkflowIssue("externalInputs 引用了未知计划节点。", nodeID: nodeID, code: "workflow.validation.externalInputUnknownNode") }
            let ports = try inputPorts(for: step)
            for (name, value) in values {
                guard let port = ports[name] else {
                    throw WorkflowIssue("externalInputs 引用了未知端口。", nodeID: nodeID, port: name, code: "workflow.validation.externalInputUnknownPort")
                }
                if step.inputs.contains(where: { $0.port == name && selected.contains($0.sourceNode) }) {
                    throw WorkflowIssue("externalInputs 与计划内连接重复。", nodeID: nodeID, port: name, code: "workflow.validation.externalInputConnectionConflict")
                }
                try validateValue(value, port: port, nodeID: nodeID, name: name)
            }
        }
    }

    private func validateCheckpoint() throws {
        guard let checkpoint else { throw WorkflowIssue("计划恢复点不存在。", code: "workflow.issue.planCheckpointMissing") }
        try checkpoint.batchSeeds?.validate(in: checkpoint, registry: registry)
        guard checkpoint.plan.version == 1 else { throw WorkflowIssue("不支持的结构化计划版本。", code: "workflow.issue.planVersionUnsupported") }
        guard Set(checkpoint.plan.steps.map(\.node.id)).count == checkpoint.plan.steps.count else {
            throw WorkflowIssue("顶层计划节点身份重复。", code: "workflow.issue.duplicateTopLevelNode")
        }
        guard checkpoint.records.allSatisfy({ $0.address.runID == checkpoint.runID }) else {
            throw WorkflowIssue("调用记录引用了不同的 runID。", code: "workflow.issue.callRunIDMismatch")
        }
        guard Set(checkpoint.records.map(\.address)).count == checkpoint.records.count else {
            throw WorkflowIssue("调用记录地址重复。", code: "workflow.issue.duplicateCallAddress")
        }
        guard Set(checkpoint.records.map(\.step.id)).count == checkpoint.records.count else {
            throw WorkflowIssue("调用记录 stepID 重复。", code: "workflow.issue.duplicateCallStepID")
        }
    }

    private func validateSubmittedWaitingDecisions() throws {
        guard let checkpoint else { throw WorkflowIssue("计划恢复点不存在。", code: "workflow.issue.planCheckpointMissing") }
        for record in checkpoint.records where record.step.status == .waiting {
            guard let task = record.step.humanTask else { continue }
            guard task.id == record.step.id else {
                throw WorkflowIssue("人工任务身份与实际 stepID 不一致。", nodeID: record.step.node.id, code: "workflow.validation.humanTaskActualStepMismatch")
            }
            if !task.rejected, let decision = task.decision {
                try decision.validate(as: task.resultSchema)
            }
        }
    }

    private func validateResumeCheckpoint(
        held: WorkflowPlanCheckpoint,
        supplied: WorkflowPlanCheckpoint
    ) throws {
        guard held.state == supplied.state,
              held.outputs == supplied.outputs,
              held.error == supplied.error,
              held.records.count == supplied.records.count else {
            throw WorkflowIssue("收到过期或被改写的恢复点。", code: "workflow.issue.checkpointStale")
        }
        for (old, new) in zip(held.records, supplied.records) {
            guard old.address == new.address, old.loopExit == new.loopExit else {
                throw WorkflowIssue("恢复点调用地址或循环状态被改写。", code: "workflow.issue.checkpointCallChanged")
            }
            if old.step.status != .waiting {
                guard old.step == new.step else { throw WorkflowIssue("非等待步骤的快照不可改写。", code: "workflow.issue.nonwaitingSnapshotImmutable") }
                continue
            }
            var oldStep = old.step
            var newStep = new.step
            oldStep.decision = nil
            newStep.decision = nil
            oldStep.containerSelectionDraft = nil
            newStep.containerSelectionDraft = nil
            oldStep.reviewTextDraft = nil
            newStep.reviewTextDraft = nil
            if var oldTask = oldStep.humanTask, var newTask = newStep.humanTask {
                oldTask.draft = nil
                oldTask.decision = nil
                oldTask.rejected = false
                newTask.draft = nil
                newTask.decision = nil
                newTask.rejected = false
                oldStep.humanTask = oldTask
                newStep.humanTask = newTask
            }
            guard oldStep == newStep else {
                throw WorkflowIssue("等待步骤只能更新草稿或明确决定。", code: "workflow.issue.waitingStepChangesLimited")
            }
        }
    }

    private func inputPorts(for step: WorkflowPlannedStep) throws -> [String: RuntimePort] {
        if case .invoke(_, let body) = step.kind {
            return Dictionary(uniqueKeysWithValues: body.interface.inputs.map {
                ($0.name, RuntimePort(kinds: $0.type.portKinds, required: $0.required, schema: $0.type))
            })
        }
        guard let definition = registry.definition(for: step.node) else {
            throw WorkflowIssue("未知操作。", nodeID: step.node.id, code: "workflow.validation.unknownOperation")
        }
        return Dictionary(uniqueKeysWithValues: definition.inputs.map {
            ($0.id, RuntimePort(kinds: $0.kinds, required: $0.required, schema: nil))
        })
    }

    private func outputPorts(for step: WorkflowPlannedStep) throws -> [String: RuntimePort] {
        if case .invoke(_, let body) = step.kind {
            return Dictionary(uniqueKeysWithValues: body.interface.outputs.map {
                ($0.name, RuntimePort(kinds: $0.schema.portKinds, required: true, schema: $0.schema))
            })
        }
        guard let definition = registry.definition(for: step.node) else {
            throw WorkflowIssue("未知操作。", nodeID: step.node.id, code: "workflow.validation.unknownOperation")
        }
        return Dictionary(uniqueKeysWithValues: definition.outputs.map { port in
            let required: Bool
            switch step.kind {
            case .branch, .map:
                required = port.id == "output"
            default:
                required = port.required
            }
            return (port.id, RuntimePort(kinds: port.kinds, required: required, schema: nil))
        })
    }

    private func validatePortValues(
        _ values: [String: WorkflowValue],
        ports: [String: RuntimePort],
        nodeID: UUID,
        requireAll: Bool,
        address: WorkflowExecutionAddress? = nil
    ) throws {
        for name in values.keys where ports[name] == nil {
            throw WorkflowIssue("收到未知输入。", nodeID: nodeID, port: name, code: "workflow.validation.unknownInput")
        }
        if requireAll {
            for (name, port) in ports where port.required && values[name] == nil {
                let location = address.map { "；地址 \(describe($0))" } ?? ""
                throw WorkflowIssue("输入尚未就绪\(location)。", nodeID: nodeID, port: name, code: address == nil ? "workflow.validation.boundInputNotReady" : "workflow.validation.inputNotReadyAtAddress", arguments: address.map { ["address": describe($0)] } ?? [:])
            }
        }
        for (name, value) in values {
            try validateValue(value, port: ports[name]!, nodeID: nodeID, name: name)
        }
    }

    private func validateValue(_ value: WorkflowValue, port: RuntimePort, nodeID: UUID, name: String) throws {
        guard port.kinds.contains(value.kind) else {
            throw WorkflowIssue("输入实际类型不兼容。", nodeID: nodeID, port: name, code: "workflow.validation.inputTypeMismatch")
        }
        if case .data(let datum) = value {
            try datum.validate()
            if let schema = port.schema { try datum.validate(as: schema) }
        }
    }

    private func nodeForArguments(
        _ original: WorkflowNode,
        arguments: [String: WorkflowDatum],
        interface: WorkflowGraphInterface
    ) throws -> WorkflowNode {
        guard original.operationID == "d.value.input",
              let name = original.parameters["publicName"]?.string,
              !name.isEmpty,
              let field = interface.inputs.first(where: { $0.name == name }),
              let value = arguments[name] else { return original }
        try value.validate(as: field.type)
        var node = original
        var configuration = node.dataConfiguration ?? .init()
        configuration.value = value
        node.dataConfiguration = configuration
        return node
    }

    private func validateArguments(
        _ arguments: [String: WorkflowDatum],
        plan: WorkflowPlan,
        base: WorkflowExecutionAddress,
        allowExtra: Bool
    ) throws {
        let interface = plan.interface
        let fields = Dictionary(uniqueKeysWithValues: interface.inputs.map { ($0.name, $0) })
        if !allowExtra {
            for name in arguments.keys where fields[name] == nil {
                throw WorkflowIssue("收到未声明的流程参数：\(name)。", code: "workflow.issue.undeclaredWorkflowArgument", arguments: ["name": String(describing: name)])
            }
        }
        for (name, field) in fields {
            guard let value = arguments[name] else {
                if field.required {
                    let nodeID = plan.steps.first {
                        $0.node.operationID == "d.value.input" && $0.node.parameters["publicName"]?.string == name
                    }?.node.id
                    let address = nodeID.map { base.appending(.node($0)) } ?? base
                    throw WorkflowIssue(
                        "缺少必填流程参数；地址 \(describe(address))。",
                        nodeID: nodeID, port: name
                    , code: "workflow.validation.missingArgumentAtCallAddress", arguments: ["address": String(describing: describe(address))])
                }
                continue
            }
            try value.validate(as: field.type)
        }
    }

    private func collectOutputs(_ plan: WorkflowPlan, base: WorkflowExecutionAddress) throws -> [String: WorkflowValue] {
        if !plan.interface.outputs.isEmpty {
            var result: [String: WorkflowValue] = [:]
            for output in plan.interface.outputs {
                let address = base.appending(.node(output.nodeID))
                guard let value = record(at: address)?.step.outputs[output.port], let datum = value.datum else {
                    throw WorkflowIssue("流程命名输出尚未产生。", nodeID: output.nodeID, port: output.port, code: "workflow.validation.namedOutputNotProduced")
                }
                try datum.validate(as: output.schema)
                result[output.name] = value
            }
            return result
        }
        guard let last = plan.steps.last else { return [:] }
        return record(at: base.appending(.node(last.node.id)))?.step.outputs ?? [:]
    }

    private func requiredDatum(_ value: WorkflowValue?, node: WorkflowNode, port: String) throws -> WorkflowDatum {
        guard let datum = value?.datum else { throw WorkflowIssue("控制输入必须是结构化数据。", nodeID: node.id, port: port, code: "workflow.validation.structuredControlInputRequired") }
        try datum.validate()
        return datum
    }

    private func sharedFields(_ value: WorkflowValue?, node: WorkflowNode) throws -> [String: WorkflowDatum] {
        guard let value else { return [:] }
        let datum = try requiredDatum(value, node: node, port: "shared")
        guard case .record(_, let fields) = datum else {
            throw WorkflowIssue("shared 必须是记录。", nodeID: node.id, port: "shared", code: "workflow.validation.sharedRecordRequired")
        }
        return fields
    }

    private func bodyOutput(_ interface: WorkflowGraphInterface, purpose: String) throws -> WorkflowNamedOutput {
        if let output = interface.outputs.first(where: { $0.name == "output" }) { return output }
        guard interface.outputs.count == 1, let output = interface.outputs.first else {
            throw WorkflowIssue("\(purpose) body 必须声明 output 或唯一命名输出。", code: "workflow.issue.bodyOutputRequired", arguments: ["purpose": String(describing: purpose)])
        }
        return output
    }

    private func loopBodyOutput(_ interface: WorkflowGraphInterface) throws -> WorkflowNamedOutput {
        if let output = interface.outputs.first(where: { $0.name == "state" }) { return output }
        return try bodyOutput(interface, purpose: "Loop")
    }

    private func setLoopExit(_ value: WorkflowLoopExit, at address: WorkflowExecutionAddress) throws {
        try updateRecord(at: address) { $0.loopExit = value }
    }

    private func honorRequests() async throws {
        if stopRequested {
            guard var value = checkpoint else { throw WorkflowIssue("计划恢复点不存在。", code: "workflow.issue.planCheckpointMissing") }
            value.state = .cancelled
            value.error = nil
            for index in value.records.indices where value.records[index].step.status == .running {
                value.records[index].step.status = .cancelled
            }
            checkpoint = value
            try await persist()
            throw PlanSuspension.stopped
        }
        if pauseRequested {
            guard var value = checkpoint else { throw WorkflowIssue("计划恢复点不存在。", code: "workflow.issue.planCheckpointMissing") }
            value.state = .paused
            value.error = nil
            checkpoint = value
            try await persist()
            throw PlanSuspension.paused
        }
    }

    private func wait() async throws -> Never {
        guard var value = checkpoint else { throw WorkflowIssue("计划恢复点不存在。", code: "workflow.issue.planCheckpointMissing") }
        value.state = .waiting
        value.error = nil
        checkpoint = value
        try await persist()
        throw PlanSuspension.waiting
    }

    private func cancelPlan(reason: String) async throws -> Never {
        guard var value = checkpoint else { throw WorkflowIssue("计划恢复点不存在。", code: "workflow.issue.planCheckpointMissing") }
        value.state = .cancelled
        value.error = reason
        checkpoint = value
        try await persist()
        throw PlanSuspension.stopped
    }

    private func persist() async throws {
        guard var value = checkpoint else { throw WorkflowIssue("计划恢复点不存在。", code: "workflow.issue.planCheckpointMissing") }
        do {
            try await save(value)
        } catch {
            value = retainingSaveFailure(error, in: value)
            checkpoint = value
            throw error
        }
    }

    private func retrySavingCheckpoint() async throws {
        guard let saving = checkpoint, saving.state == .saving else { return }
        do {
            try await save(saving)
        } catch {
            let failed = retainingSaveFailure(error, in: saving)
            checkpoint = failed
            if failed.records.contains(where: { $0.address.path.count == 1 && $0.step.status == .failed }) {
                throw WorkflowIssue(failed.error ?? error.localizedDescription, code: failed.errorCode, arguments: failed.errorArguments ?? [:])
            }
            throw error
        }
        let resumedState = derivedState(saving)
        var resumedOutputs = saving.outputs
        if resumedState == .completed {
            let base = WorkflowExecutionAddress(runID: saving.runID)
            resumedOutputs = try collectOutputs(saving.plan, base: base)
        }
        var resumed = saving
        resumed.outputs = resumedOutputs
        resumed.state = resumedState
        resumed.error = resumedState == .failed ? saving.error ?? derivedError(saving, state: resumedState) : derivedError(saving, state: resumedState)
        if resumed.error != nil {
            let primary = saving.records.last(where: { $0.step.error != nil })?.step
            resumed.errorCode = primary?.errorCode; resumed.errorArguments = primary?.errorArguments
        }
        checkpoint = resumed
        try await persist()
    }

    private func retainingSaveFailure(_ error: any Error, in supplied: WorkflowPlanCheckpoint) -> WorkflowPlanCheckpoint {
        var value = supplied
        value.state = .saving
        let primary = value.records.last(where: { $0.address.path.count == 1 && $0.step.status == .failed })?.step
        if let reason = primary?.error {
            value.error = "\(reason)\n失败记录保存错误：\(error.localizedDescription)"
            value.errorCode = primary?.errorCode; value.errorArguments = primary?.errorArguments
        } else { value.error = "Save failed: \(error.localizedDescription)" }
        value.saveErrorCode = WorkflowIssue.presentation(for: error)?.code ?? "workflow.status.pendingSave"
        value.saveErrorArguments = WorkflowIssue.presentation(for: error)?.arguments
        return value
    }

    private func derivedState(_ value: WorkflowPlanCheckpoint) -> WorkflowPlanState {
        if value.records.contains(where: { $0.step.status == .waiting }) { return .waiting }
        let top = value.plan.steps.map { step in
            value.records.first { $0.address == WorkflowExecutionAddress(runID: value.runID, path: [.node(step.node.id)]) }
        }
        if !top.isEmpty && top.allSatisfy({ record in
            guard let record else { return false }
            return [.completed, .partial].contains(record.step.status)
        }) { return .completed }
        if top.contains(where: { $0?.step.status == .failed }) { return .failed }
        if top.contains(where: { record in
            guard let status = record?.step.status else { return false }
            return [.cancelled, .rejected].contains(status)
        }) { return .cancelled }
        return .running
    }

    private func derivedError(_ value: WorkflowPlanCheckpoint, state: WorkflowPlanState) -> String? {
        switch state {
        case .failed, .cancelled:
            return value.records.last(where: { $0.step.error != nil })?.step.error
        default:
            return nil
        }
    }

    private func appendRecord(_ record: WorkflowPlanCallRecord) {
        guard var value = checkpoint else { return }
        value.records.append(record)
        checkpoint = value
    }

    private func record(at address: WorkflowExecutionAddress) -> WorkflowPlanCallRecord? {
        checkpoint?.records.first { $0.address == address }
    }

    private func updateRecord(
        at address: WorkflowExecutionAddress,
        _ update: (inout WorkflowPlanCallRecord) throws -> Void
    ) throws {
        guard var value = checkpoint,
              let index = value.records.firstIndex(where: { $0.address == address }) else {
            throw WorkflowIssue("计划调用记录不存在。", code: "workflow.issue.planCallMissing")
        }
        try update(&value.records[index])
        checkpoint = value
    }

    private func currentCheckpoint() throws -> WorkflowPlanCheckpoint {
        guard let checkpoint else { throw WorkflowIssue("计划恢复点不存在。", code: "workflow.issue.planCheckpointMissing") }
        return checkpoint
    }

    private func validateDataSchema(_ schema: WorkflowDataSchema, path: String, depth: Int = 0) throws {
        guard depth <= 24 else { throw WorkflowIssue("\(path)：结构层级超过上限。", code: "workflow.issue.schemaDepthLimit", arguments: ["path": String(describing: path)]) }
        switch schema {
        case .text, .boolean, .asset:
            break
        case .number(let unit):
            if let unit, unit.utf8.count > 256 { throw WorkflowIssue("\(path)：单位名称过长。", code: "workflow.issue.schemaUnitLength", arguments: ["path": String(describing: path)]) }
        case .enumeration(let choices):
            guard !choices.isEmpty, Set(choices).count == choices.count,
                  choices.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 256 }) else {
                throw WorkflowIssue("\(path)：枚举选项无效或重复。", code: "workflow.issue.schemaEnumInvalid", arguments: ["path": String(describing: path)])
            }
        case .record(let fields):
            guard fields.count <= 256, Set(fields.map(\.name)).count == fields.count else {
                throw WorkflowIssue("\(path)：记录字段无效或重复。", code: "workflow.issue.schemaFieldsInvalid", arguments: ["path": String(describing: path)])
            }
            for field in fields {
                try validateDataSchema(field.type, path: path + "." + field.name, depth: depth + 1)
            }
        case .list(let item), .optional(let item), .result(let item):
            try validateDataSchema(item, path: path, depth: depth + 1)
        }
    }

    private func describe(_ address: WorkflowExecutionAddress) -> String {
        let path = address.path.map { component -> String in
            switch component {
            case .node(let id): return "node:\(id.uuidString)"
            case .branch(let selected): return "branch:\(selected ? "then" : "otherwise")"
            case .item(let id): return "item:\(id)"
            case .iteration(let value): return "iteration:\(value)"
            case .tool(let reference): return "tool:\(reference.id.uuidString)@\(reference.version)"
            }
        }.joined(separator: "/")
        return path.isEmpty ? address.runID.uuidString : address.runID.uuidString + "/" + path
    }
}

private enum PlanSuspension: Error {
    case waiting
    case paused
    case stopped
}

private struct RuntimePort {
    let kinds: [WorkflowDataKind]
    let required: Bool
    let schema: WorkflowDataSchema?
}
