import DInference
import Foundation

/// Application-owned exact file preparation. The host verifies the complete
/// same-model closure and holds its installation lease until runtime drain.
public struct PreparedInferenceModel: Sendable {
    public let reference: ModelReference
    public let preparationIdentity: String
    public let release: @Sendable () async -> Void
    public init(reference: ModelReference, preparationIdentity: String,
                release: @escaping @Sendable () async -> Void) {
        self.reference = reference; self.preparationIdentity = preparationIdentity; self.release = release
    }
}

/// A bounded scheduler: interactive before background, FIFO within each class. Actor reentrancy alone does not serialize whole async jobs;
/// activeRunID is an explicit lease retained through estimate, execute, drain, and release.
public actor InferenceRuntime: InferenceEngine {
    private struct Entry {
        let token: UUID
        let submittedUptime: TimeInterval
        var admittedUptime: TimeInterval? = nil
        let request: InferenceRequest
        let backend: any InferenceBackend
        let events: BoundedInferenceEvents
        let completion: RunCompletion
        let approvedPressurePlan: InferenceExecutionPlan?
        let workspaceID: UUID?
        var cancellationRequested = false
        var pressureStopped = false
    }

    private let configuration: RuntimeConfiguration
    private let backends: [String: any InferenceBackend]
    private var quarantinedWorkspace: UUID?
    private var workspaces: [UUID: [String: any InferenceBackend]] = [:]

    /// The composition root supplies fresh adapters rooted in a private cache.
    /// They share this actor's queue, pressure decisions, cancellation and drain.
    /// Nothing in a saved request can select a workspace or change its root.
    public struct Workspace: InferenceEngine {
        fileprivate let runtime: InferenceRuntime
        fileprivate let id: UUID

        public func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
            try await runtime.submit(request, backendID: backendID, approvedPressurePlan: nil, workspaceID: id)
        }

        public func finish() async throws { try await runtime.retire(id) }
    }

    public func workspace(backends candidates: [any InferenceBackend]) throws -> Workspace {
        guard !isClosed else { throw InferenceFailure.runtimeClosed }
        var registry: [String: any InferenceBackend] = [:]
        for candidate in candidates {
            let key = candidate.descriptor.id
            guard backends[key]?.descriptor == candidate.descriptor,
                  registry.updateValue(candidate, forKey: key) == nil else {
                throw InferenceFailure.unknownBackend(key)
            }
        }
        let id = UUID()
        workspaces[id] = registry
        return Workspace(runtime: self, id: id)
    }

    private func retire(_ id: UUID) throws {
        guard quarantinedWorkspace != id else {
            throw InferenceFailure.resourceCleanupUnconfirmed("Private outputs still in use")
        }
        guard !entries.values.contains(where: { $0.workspaceID == id }) else {
            throw InferenceFailure.invalidRequest("Workspace still active")
        }
        workspaces.removeValue(forKey: id)
    }
    private let decideLowMemory: (@Sendable (LowMemoryProposal) async throws -> LowMemoryDecision)?
    private let prepareModelFiles: (@Sendable (InferenceRequest, UUID) async throws -> PreparedInferenceModel?)?
    private var entries: [UUID: Entry] = [:]
    private var queue: [UUID] = []
    private var activeRunID: UUID?
    private var phase: RuntimeSnapshot.Phase?
    private var reservedBytes: UInt64 = 0
    private var worker: Task<Void, Never>?
    private var isClosed = false
    private var lowMemoryMethod: LowMemoryMethod?
    private let observeMemoryPressure: RuntimeMemoryPressureObservation
    private var pressureMonitoredToken: UUID?

    public init(backends: [any InferenceBackend], configuration: RuntimeConfiguration,
                decideLowMemory: (@Sendable (LowMemoryProposal) async throws -> LowMemoryDecision)? = nil,
                prepareModelFiles: (@Sendable (InferenceRequest, UUID) async throws -> PreparedInferenceModel?)? = nil,
                observeMemoryPressure: @escaping RuntimeMemoryPressureObservation = RuntimeMemoryPressure.observe) throws {
        var registry: [String: any InferenceBackend] = [:]
        for backend in backends {
            let id = backend.descriptor.id
            guard !id.isEmpty, registry[id] == nil else {
                throw InferenceFailure.invalidRequest("Backend IDs must be unique and nonempty.")
            }
            registry[id] = backend
        }
        self.backends = registry
        self.configuration = configuration
        self.decideLowMemory = decideLowMemory
        self.prepareModelFiles = prepareModelFiles
        self.observeMemoryPressure = observeMemoryPressure
    }

    public func submit(_ request: InferenceRequest, backendID: String) throws -> InferenceRun {
        try submit(request, backendID: backendID, approvedPressurePlan: nil)
    }

    private func submit(_ request: InferenceRequest, backendID: String,
                        approvedPressurePlan: InferenceExecutionPlan?, workspaceID: UUID? = nil) throws -> InferenceRun {
        try Task.checkCancellation()
        guard !isClosed else { throw InferenceFailure.runtimeClosed }
        try request.validate()
        let budget = try configuration.budget(for: request)
        let registry: [String: any InferenceBackend]
        if let workspaceID {
            guard let scoped = workspaces[workspaceID] else { throw InferenceFailure.runtimeClosed }
            registry = scoped
        } else { registry = backends }
        guard let backend = registry[backendID] else { throw InferenceFailure.unknownBackend(backendID) }
        let admitted: InferenceRequest
        if backend is any DeclaredEngineBackend, request.memoryBudgetBytes == nil {
            // Resolve the host default only on the execution copy, including pressure retries.
            admitted = try request.resolvingDefaultBudget(budget)
        } else { admitted = request }
        guard backend.descriptor.capabilities.contains(request.input.capability) else {
            throw InferenceFailure.unsupportedCapability(request.input.capability)
        }
        guard entries[request.id] == nil else { throw InferenceFailure.duplicateRun }
        guard activeRunID == nil || queue.count < configuration.maximumQueuedRuns else {
            throw InferenceFailure.queueFull
        }
        let events = BoundedInferenceEvents(capacity: configuration.eventBufferCapacity)
        let completion = RunCompletion()
        let id = request.id
        let token = UUID()
        entries[id] = Entry(token: token, submittedUptime: ProcessInfo.processInfo.systemUptime,
                            request: admitted, backend: backend,
                            events: events, completion: completion, approvedPressurePlan: approvedPressurePlan, workspaceID: workspaceID)
        if request.priority != .background,
           let background = queue.firstIndex(where: { entries[$0]?.request.priority == .background }) {
            queue.insert(id, at: background)
        } else { queue.append(id) }
        startNextIfIdle()
        return InferenceRun(id: id, nextEvent: { try await events.next() },
                            cancel: { [weak self] in
                                await completion.invalidatePressureRetry()
                                await self?.cancel(id, token: token)
                            },
                            outcome: { await completion.wait() },
                            executionRecord: { await completion.record() },
                            pressureRetry: { [weak self] in
                                guard let plan = await completion.pressureRetry() else { return nil }
                                return InferencePressureRetry(plan: plan) { [weak self] in
                                    try await completion.consumePressureRetry()
                                    guard let self else { throw InferenceFailure.runtimeClosed }
                                    return try await self.submit(request, backendID: backendID, approvedPressurePlan: plan, workspaceID: workspaceID)
                                }
                            })
    }

    public func snapshot() -> RuntimeSnapshot {
        RuntimeSnapshot(activeRunID: activeRunID, phase: phase,
                        queuedRunIDs: queue, reservedBytes: reservedBytes, lowMemoryMethod: lowMemoryMethod,
                        admittedUptime: activeRunID.flatMap { entries[$0]?.admittedUptime })
    }

    /// Requests cancellation. The active slot remains occupied until the backend actually drains.
    public func cancel(_ id: UUID) async {
        guard var entry = entries[id] else { return }
        entry.cancellationRequested = true
        entries[id] = entry
        if activeRunID == id {
            phase = .cancelling
            worker?.cancel()
            await entry.events.cancelProduction()
        } else {
            queue.removeAll { $0 == id }
            entries.removeValue(forKey: id)
            await entry.events.finish(.failure(CancellationError()))
            await entry.completion.resolve(.cancelled)
        }
    }

    // A stale run handle must never cancel a newer submission that reused the same public ID.
    private func cancel(_ id: UUID, token: UUID) async {
        guard entries[id]?.token == token else { return }
        await cancel(id)
    }

    /// Cancels the current batch. Later submissions remain allowed; use shutdown() for teardown.
    public func cancelAllAndWait() async {
        let batch = entries
        let activeAtCancellation = activeRunID
        queue.removeAll()
        // Mark the whole batch before the first await, so a queued run cannot slip into execution.
        for (id, var entry) in batch {
            entry.cancellationRequested = true
            if activeAtCancellation == id {
                entries[id] = entry
                phase = .cancelling
            } else {
                entries.removeValue(forKey: id)

            }
        }
        worker?.cancel()
        if let activeAtCancellation, let entry = batch[activeAtCancellation] {
            await entry.events.cancelProduction()
        }
        for (id, entry) in batch where id != activeAtCancellation {
            await entry.events.finish(.failure(CancellationError()))
            await entry.completion.resolve(.cancelled)
        }
        for entry in batch.values { _ = await entry.completion.wait() }
    }

    /// Permanently closes admission, then waits for this runtime's work to drain.
    /// Cooperative cancellation cannot forcibly stop an unresponsive in-process backend.
    public func shutdown() async {
        isClosed = true
        await cancelAllAndWait()
    }

    private func startNextIfIdle() {
        guard activeRunID == nil, !queue.isEmpty else { return }
        let id = queue.removeFirst()
        activeRunID = id
        phase = .preparing
        worker = Task { await self.perform(id) }
    }

    private func perform(_ id: UUID) async {
        guard let entry = entries[id] else { return }
        var outcome: RunOutcome
        var record: InferenceExecutionRecord?
        var preparedModel: PreparedInferenceModel?
        var stopPressureObservation: (@Sendable () async -> Void)?
        do {
            try checkCancellation(id)
            let budget = try configuration.budget(for: entry.request)
            var assessment = InferenceExecutionRecord(request: entry.request, backend: entry.backend.descriptor, budget: budget, submissionID: entry.token)
            record = assessment
            let estimate = try await entry.backend.estimate(entry.request)
            try checkCancellation(id)
            guard estimate.peakBytes > 0 else { throw InferenceFailure.invalidResourceEstimate }
            assessment.preferredEstimate = estimate
            record = assessment
            var chosenPlan = entry.approvedPressurePlan
            var selectedEstimate = estimate
            if let plan = chosenPlan {
                guard let planner = entry.backend as? any InferenceExecutionPlanning else {
                    throw InferenceFailure.lowMemoryDecisionRequired
                }
                try plan.validateSemantics(original: entry.request)
                try await planner.validate(plan, for: entry.request)
                try checkCancellation(id)
                selectedEstimate = try await entry.backend.estimate(plan.request)
                try checkCancellation(id)
                guard selectedEstimate.peakBytes > 0 else { throw InferenceFailure.invalidResourceEstimate }
                guard selectedEstimate.peakBytes <= budget else {
                    throw InferenceFailure.memoryBudgetExceeded(required: selectedEstimate.peakBytes, limit: budget)
                }
                assessment.method = plan.method
                assessment.lowMemoryEstimate = selectedEstimate
                assessment.strategyVersion = plan.strategyVersion
                assessment.modelIdentityToken = plan.modelIdentityToken
                assessment.decision = .allowOnce
                assessment.explicitlySelected = true
                record = assessment
            } else if estimate.fit(within: budget) == .overBudget {
                guard entry.request.loadingSelection == .automatic,
                      entry.request.explicitLowMemoryMethod == nil,
                      let planner = entry.backend as? any InferenceExecutionPlanning else {
                    assessment.reason = entry.request.loadingSelection == .automatic && entry.request.explicitLowMemoryMethod == nil
                        ? "noSupportedPlan" : "fixedOverBudget"
                    record = assessment
                    throw InferenceFailure.memoryBudgetExceeded(required: estimate.peakBytes, limit: budget)
                }
                let plans = try await planner.lowMemoryPlans(for: entry.request)
                try checkCancellation(id)
                // Current backends expose one strategy; this is a bounded list, not a planner search.
                guard plans.count <= 4 else { throw InferenceFailure.invalidResourceEstimate }
                for plan in plans {
                    try checkCancellation(id)
                    try plan.validateSemantics(original: entry.request)
                    try await planner.validate(plan, for: entry.request)
                    try checkCancellation(id)
                    let candidate = try await entry.backend.estimate(plan.request)
                    try checkCancellation(id)
                    guard candidate.peakBytes > 0 else { throw InferenceFailure.invalidResourceEstimate }
                    assessment.candidates.append(.init(plan: plan, estimate: candidate, budget: budget))
                    record = assessment
                    if candidate.peakBytes <= budget {
                        chosenPlan = plan; selectedEstimate = candidate; break
                    }
                }
                guard let plan = chosenPlan else {
                    assessment.reason = plans.isEmpty ? "noSupportedPlan" : "noSupportedPlanWithinBudget"; record = assessment
                    throw InferenceFailure.memoryBudgetExceeded(required: estimate.peakBytes, limit: budget)
                }
                assessment.method = plan.method
                assessment.lowMemoryEstimate = selectedEstimate
                assessment.strategyVersion = plan.strategyVersion
                assessment.modelIdentityToken = plan.modelIdentityToken
                assessment.state = .awaitingDecision; record = assessment
                await entry.completion.record(assessment)
                try checkCancellation(id)
                phase = .awaitingLowMemoryDecision
                guard let decideLowMemory else { throw InferenceFailure.lowMemoryDecisionRequired }
                let proposal = LowMemoryProposal(entryToken: entry.token, original: entry.request,
                    backend: entry.backend.descriptor, plan: plan, preferredEstimate: estimate,
                    estimate: selectedEstimate, budget: budget)
                let decision = try await decideLowMemory(proposal)
                try checkCancellation(id)
                guard entries[id]?.token == entry.token else { throw CancellationError() }
                assessment.decision = decision; record = assessment
                guard decision.permitsExecution else {
                    assessment.state = .stopped; record = assessment
                    throw CancellationError()
                }
                // The displayed plan cannot be replaced after consent, including a same-sized file change.
                try plan.validateSemantics(original: entry.request)
                try await planner.validate(plan, for: entry.request)
                try checkCancellation(id)
                let rechecked = try await entry.backend.estimate(plan.request)
                try checkCancellation(id)
                guard try configuration.budget(for: entry.request) == budget,
                      rechecked == selectedEstimate else {
                    throw InferenceFailure.invalidRequest("The approved execution plan changed before loading.")
                }
            }
            var executionRequest = entry.request
            // A pressure retry retains the original installation; it cannot prepare,
            // purchase, relocate, or replace files after the user's decision.
            if let prepareModelFiles, entry.approvedPressurePlan == nil {
                // This hook sees the actual selected organization, including
                // explicit low-memory requests. Low-memory consent is not file consent.
                preparedModel = try await prepareModelFiles(chosenPlan?.request ?? entry.request, entry.token)
                // Own the returned lease before observing a cancellation race.
                if let preparedModel {
                    assessment.executionModel = preparedModel.reference
                    assessment.preparationIdentity = preparedModel.preparationIdentity
                    record = assessment
                    try checkCancellation(id)
                    guard preparedModel.reference.revision == entry.request.model.revision,
                          !preparedModel.preparationIdentity.isEmpty else {
                        throw InferenceFailure.invalidRequest("Model preparation changed the exact revision or omitted its identity.")
                    }
                    executionRequest = try entry.request.bindingExecutionFiles(preparedModel.reference)
                    if let originalPlan = chosenPlan, let planner = entry.backend as? any InferenceExecutionPlanning {
                        // Never replace the approved source seal with a new baseline.
                        try await planner.validate(originalPlan, for: entry.request)
                        if preparedModel.reference == entry.request.model {
                            // Attaching a component did not change the installation. Keep
                            // the already validated low-residency plan and re-estimate it
                            // below. A new full-residency plan would lose this approval.
                            assessment.executionModelIdentityToken = originalPlan.modelIdentityToken
                        } else {
                            let replacements = try await planner.lowMemoryPlans(for: executionRequest)
                            guard replacements.count <= 4,
                                  let replacement = replacements.first(where: {
                                      $0.method == originalPlan.method && $0.strategyVersion == originalPlan.strategyVersion
                                  }) else { throw InferenceFailure.invalidRequest("Prepared files changed the selected execution strategy.") }
                            try replacement.validateSemantics(original: executionRequest)
                            try await planner.validate(replacement, for: executionRequest)
                            chosenPlan = replacement
                            assessment.executionModelIdentityToken = replacement.modelIdentityToken
                        }
                    }
                    let preparedEstimate = try await entry.backend.estimate(chosenPlan?.request ?? executionRequest)
                    guard preparedEstimate == selectedEstimate,
                          try configuration.budget(for: executionRequest) == budget else {
                        throw InferenceFailure.invalidRequest("Prepared files changed the admitted execution estimate.")
                    }
                    try checkCancellation(id)
                }
            }
            assessment.state = .selected; record = assessment
            await entry.completion.record(assessment)
            try checkCancellation(id)
            reservedBytes = selectedEstimate.peakBytes
            lowMemoryMethod = assessment.method
            phase = .running
            if selectedEstimate.fit(within: budget) == .pressureMonitored,
               chosenPlan == nil, executionRequest.explicitLowMemoryMethod == nil {
                // Speculative planning is limited to the calibrated pressure path.
                // Do not offer a retry for a transient prepared installation whose
                // runtime lease is released below. The application retains source leases.
                if preparedModel == nil, let planner = entry.backend as? any InferenceExecutionPlanning {
                    let plans = try await planner.lowMemoryPlans(for: executionRequest)
                    try checkCancellation(id)
                    guard plans.count <= 4 else { throw InferenceFailure.invalidResourceEstimate }
                    if let plan = plans.first(where: { $0.method == .layered }) {
                        try plan.validateSemantics(original: executionRequest)
                        try await planner.validate(plan, for: executionRequest)
                        try checkCancellation(id)
                        await entry.completion.offerPressureRetry(plan)
                        assessment.modelIdentityToken = plan.modelIdentityToken
                        record = assessment
                    }
                }
                try checkCancellation(id)
                pressureMonitoredToken = entry.token
                stopPressureObservation = await observeMemoryPressure { [weak self] in
                    await self?.stopForMemoryPressure(id, token: entry.token)
                }
                try checkCancellation(id)
            }
            let emit: @Sendable (InferenceOutput) async throws -> Void = { output in
                try await self.emit(output, for: id, token: entry.token)
            }
            let result: InferenceResult
            let admittedUptime = ProcessInfo.processInfo.systemUptime
            entries[id]?.admittedUptime = admittedUptime
            record?.executionStarted = true
            if let chosenPlan, let planner = entry.backend as? any InferenceExecutionPlanning {
                result = try await planner.execute(chosenPlan, for: executionRequest, emit: emit)
            } else { result = try await entry.backend.execute(executionRequest, emit: emit) }
            try checkCancellation(id)
            // Inputs and all generated output are complete. A later system warning
            // during diagnostic collection must not retroactively stop this result.
            pressureMonitoredToken = nil
            var measured = result.metadata.filter { ["mlxPeakBytes", "promptTokens", "generationTokens"].contains($0.key) }
            if selectedEstimate.safetyMarginBytes > 0 {
                measured["decodeTokensPerSecond"] = result.metadata["decodeTokensPerSecond"]
                measured["decodeIntervalSeconds"] = result.metadata["decodeIntervalSeconds"]
            }
            if !measured.isEmpty { record?.measurements = measured }
            let events = await entry.events.snapshot()
            try checkCancellation(id)
            let diagnostics = ["runtime.submittedUptime": String(entry.submittedUptime),
                "runtime.admittedUptime": String(admittedUptime),
                "runtime.events.accepted": String(events.accepted),
                "runtime.events.peakBuffered": String(events.peakBuffered),
                "runtime.events.capacity": String(configuration.eventBufferCapacity),
                "runtime.events.waits": String(events.capacityWaits),
                "runtime.events.waitSeconds": String(events.capacityWaitSeconds)]
            outcome = .completed(InferenceResult(artifacts: result.artifacts,
                metadata: result.metadata.merging(diagnostics) { _, measured in measured },
                textResponse: result.textResponse))
        } catch is CancellationError {
            outcome = .cancelled
        } catch let failure as InferenceFailure {
            // Entering execute() precedes taking the process-wide MLX lease.
            // A rejected acquisition has not started the selected computation.
            if case .executionBusy = failure {
                record?.executionStarted = false
                entries[id]?.admittedUptime = nil
            }
            outcome = .failed(failure)
        } catch {
            outcome = .failed(.backendFailed(error.localizedDescription))
        }

        // No next run may start while cleanup is suspended, even if cancellation arrives again.
        pressureMonitoredToken = nil
        phase = .releasing
        await stopPressureObservation?()
        await entry.backend.release()
        // Unknown provider lifetime keeps both source and prepared installation leases.
        if case .failed(.resourceCleanupUnconfirmed) = outcome {} else {
            await preparedModel?.release()
        }
        if entries[id]?.pressureStopped == true {
            switch outcome {
            case .failed(.inputIntegrityChanged), .failed(.resourceCleanupUnconfirmed): break
            default: outcome = .failed(.memoryPressureStopped); record?.reason = "pressureStopped"
            }
        } else if entries[id]?.cancellationRequested == true {
            // Cancellation may supersede ordinary errors, but never conceal a
            // independently verified mutation of protected input.
            switch outcome {
            case .failed(.inputIntegrityChanged), .failed(.resourceCleanupUnconfirmed): break
            default: outcome = .cancelled
            }
        }
        if var value = record {
            switch outcome {
            case .completed: value.state = .completed
            case .cancelled: if value.state != .stopped { value.state = .cancelled }
            case .failed(let failure): value.state = .failed; value.failureDiagnostic = failure.localizedDescription
            }
            record = value
        }
        // An unknown process-group lifetime is not a successful cancellation.
        // Close this runtime before any await; the affected backend separately
        // retains the process-wide compute lease. No queued operation may start.
        var refused: [Entry] = []
        if case .failed(.resourceCleanupUnconfirmed) = outcome {
            quarantinedWorkspace = entry.workspaceID
            isClosed = true
            refused = queue.compactMap { entries.removeValue(forKey: $0) }
            queue.removeAll()

        }
        // Commit all scheduler state together before the completion actor can suspend
        // us. Otherwise a resubmission can reuse id while activeRunID still identifies
        // the preceding run, and batch cancellation can strand that new queued entry.
        entries.removeValue(forKey: id)
        reservedBytes = 0
        activeRunID = nil
        phase = nil
        lowMemoryMethod = nil
        worker = nil
        if let record { await entry.completion.record(record) }
        // release has finished. A reentrant submission may start the FIFO head during
        // this await; after resuming, never clear or replace that newer run's state.
        switch outcome {
        case .completed: await entry.events.finish(.success(()))
        case .cancelled: await entry.events.finish(.failure(CancellationError()))
        case .failed(let failure): await entry.events.finish(.failure(failure))
        }
        for waiting in refused { await waiting.events.finish(.failure(InferenceFailure.runtimeClosed)) }
        await entry.completion.resolve(outcome)
        for waiting in refused { await waiting.completion.resolve(.failed(.runtimeClosed)) }
        startNextIfIdle()
    }

    private func checkCancellation(_ id: UUID) throws {
        if entries[id]?.pressureStopped == true { throw InferenceFailure.memoryPressureStopped }
        try Task.checkCancellation()
        guard entries[id]?.cancellationRequested == false else { throw CancellationError() }
    }

    private func stopForMemoryPressure(_ id: UUID, token: UUID) async {
        guard activeRunID == id, pressureMonitoredToken == token,
              var entry = entries[id], entry.token == token,
              !entry.cancellationRequested, !entry.pressureStopped else { return }
        entry.pressureStopped = true
        entries[id] = entry
        phase = .cancelling
        worker?.cancel()
        // Wake blocked producers without dropping already accepted output.
        await entry.events.cancelProduction()
    }

    private func emit(_ output: InferenceOutput, for id: UUID, token: UUID) async throws {
        guard entries[id]?.token == token else { throw CancellationError() }
        try checkCancellation(id)
        guard activeRunID == id, let entry = entries[id] else { throw CancellationError() }
        try await entry.events.send(output)
        try checkCancellation(id)
    }
}
