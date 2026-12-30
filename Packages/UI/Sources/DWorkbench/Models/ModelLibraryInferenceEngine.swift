import DInference
import Foundation

/// Application admission for exact known resource copies, including old URL caches.
/// Unknown explicit references keep their existing adapter validation path.
public struct ModelLibraryInferenceEngine: InferenceEngine {
    private let base: any InferenceEngine
    private let library: ModelLibrary
    public init(base: any InferenceEngine, library: ModelLibrary) { self.base = base; self.library = library }
    private func selectedConfiguration(_ request: InferenceRequest) -> String? {
        if case .declared(let invocation) = request.input { return invocation.modelID }
        return nil
    }
    public func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        guard let lease = try await library.acquireKnownResource(request.model, catalogID: selectedConfiguration(request)) else {
            return try await base.submit(request, backendID: backendID)
        }
        do {
            // The logical reference can describe a source package (or pitch
            // digest). The backend always receives the pinned execution lease.
            let actualModel = ModelReference(directory: lease.reference.directory, revision: request.model.revision,
                                             installationID: lease.modelID.rawValue)
            let executionRequest = try request.bindingExecutionFiles(actualModel)
            let preparation = try await library.preparationIdentity(for: lease)
            let run = try await base.submit(executionRequest, backendID: backendID)
            return wrap(run, lease: lease, original: request, execution: executionRequest, preparation: preparation)
        } catch { await library.release(lease); throw error }
    }

    private func wrap(_ run: InferenceRun, lease: ModelUsageLease, original: InferenceRequest,
                      execution: InferenceRequest, preparation: String?) -> InferenceRun {
        let cursor = ModelLibraryEventCursor(run.events)
        let completion = Task {
            let result = await run.outcome()
            if case .failed(.resourceCleanupUnconfirmed) = result { return result }
            await library.release(lease)
            return result
        }
        return .init(id: run.id, nextEvent: { try await cursor.next() },
            cancel: { await run.cancel() }, outcome: { await completion.value },
            executionRecord: {
                await run.executionRecord()?.retainingSource(original.model, execution: execution.model, preparation: preparation)
            }, pressureRetry: {
                guard case .failed(.memoryPressureStopped) = await completion.value,
                      let sealed = await run.pressureRetry(),
                      (try? sealed.plan.validateSemantics(original: execution)) != nil,
                      let sourceRequest = try? original.lowMemoryRequest(method: sealed.plan.method) else { return nil }
                // Present the original model to the caller. The backend retains the exact
                // execution request and file seal that it checked before the resident run.
                let plan = InferenceExecutionPlan(request: sourceRequest, method: sealed.plan.method,
                    strategyVersion: sealed.plan.strategyVersion, modelIdentityToken: sealed.plan.modelIdentityToken)
                return InferencePressureRetry(plan: plan) {
                    try Task.checkCancellation()
                    guard let renewed = try await library.acquireKnownResource(original.model, catalogID: self.selectedConfiguration(original)) else {
                        throw ModelLibraryError.unavailable("The model installation record has changed or been removed.",
                            presentationCode: "state.failure.modelInstallationChangedOrRemoved")
                    }
                    do {
                        guard renewed.modelID == lease.modelID, renewed.reference == lease.reference,
                              try await library.preparationIdentity(for: renewed) == preparation else {
                            throw ModelLibraryError.unavailable("The model installation record has changed or been removed.",
                            presentationCode: "state.failure.modelInstallationChangedOrRemoved")
                        }
                        try Task.checkCancellation()
                        let retry = try await sealed.start()
                        return wrap(retry, lease: renewed, original: sourceRequest,
                                    execution: sealed.plan.request, preparation: preparation)
                    } catch {
                        await library.release(renewed)
                        throw error
                    }
                }
            })
    }
}
private actor ModelLibraryEventCursor {
    private var iterator: InferenceEvents.AsyncIterator?
    init(_ events: InferenceEvents) { iterator = events.makeAsyncIterator() }
    func next() async throws -> InferenceOutput? {
        guard var current = iterator else { throw InferenceFailure.invalidRequest("Model event stream has one consumer.") }
        iterator = nil
        defer { iterator = current }
        return try await current.next(isolation: self)
    }
}
