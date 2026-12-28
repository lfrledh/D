import DInference
import Foundation
import DWorkbench

actor ChatPresentationNoInference: InferenceEngine {
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        throw DIssue("Presentation fixture must not run inference")
    }
}

actor ChatPresentationStreamEngine: InferenceEngine {
    private var outcomeWaiter: CheckedContinuation<Void, Never>?
    private var released = false
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        let text = String(repeating: "流式文字与 Unicode 👩🏽‍🎨\n", count: 100)
        return .init(id: request.id, events: AsyncThrowingStream { continuation in
            continuation.yield(.textDelta(text)); continuation.finish()
        }, cancel: { await self.release() }, outcome: {
            await self.waitForRelease()
            return .cancelled
        })
    }
    private func waitForRelease() async {
        if released { return }
        await withCheckedContinuation { outcomeWaiter = $0 }
    }
    func release() {
        released = true
        outcomeWaiter?.resume(); outcomeWaiter = nil
    }
}

actor ChatPresentationGatedStreamEngine: InferenceEngine {
    private var continuation: AsyncThrowingStream<InferenceOutput, Error>.Continuation?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var drained = false
    private var completedResponse: TextResponse?
    private(set) var cancellationSeen = false
    private(set) var submissions = 0
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        submissions += 1
        let pair = AsyncThrowingStream<InferenceOutput, Error>.makeStream()
        continuation = pair.continuation
        return .init(id: request.id, events: pair.stream,
            cancel: { await self.cancel() }, outcome: {
                await self.waitForDrain()
                return await self.result()
            })
    }
    func emit(_ text: String) { continuation?.yield(.textDelta(text)) }
    func body(_ text: String) { continuation?.yield(.textPartial(raw: text, reasoning: "", text: text)) }
    func think(_ text: String) { continuation?.yield(.textPartial(raw: text, reasoning: text, text: "")) }
    private func cancel() { cancellationSeen = true; continuation?.finish() }
    private func waitForDrain() async {
        if drained { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func result() -> RunOutcome {
        if let completedResponse { return .completed(.init(textResponse: completedResponse)) }
        return .cancelled
    }
    func drain(response: TextResponse? = nil) {
        completedResponse = response
        drained = true; continuation?.finish()
        let pending = waiters; waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}
