import DInference
import Foundation

/// One signed host and one bounded event channel for every out-of-process implementation.
/// The executable, host and implementation URLs come from the verified engine package.
/// Only the host's anonymous request descriptor is sent to the child as standard input.
public struct SubprocessModelEngine: ModelEngine {
    private let interpreter, host, implementation, workspace: URL
    private let environment: [String: String]
    private let timeout, grace: TimeInterval

    public init(interpreter: URL, host: URL, implementation: URL, workspace: URL,
                environment: [String: String], timeout: TimeInterval, grace: TimeInterval = 2) throws {
        guard [interpreter, host, implementation, workspace].allSatisfy({ $0.isFileURL && $0.path.hasPrefix("/") }),
              timeout.isFinite, timeout > 0, grace.isFinite, grace > 0 else { throw InferenceFailure.invalidRequest("Invalid engine launch") }
        self.interpreter = interpreter
        self.host = host
        self.implementation = implementation
        self.workspace = workspace
        self.environment = environment
        self.timeout = timeout
        self.grace = grace
    }

    private struct Input<Value: Encodable>: Encodable {
        let id: UUID
        let action: String
        let declaration: EngineDeclaration
        let payload: Value
        let `protocol` = "d-engine/1"
    }
    private struct Probe: Encodable {
        let model: ModelReference
        let residency: EngineResidency
    }
    private struct Message<Value: Decodable>: Decodable {
        let `protocol`: String
        let id: UUID
        let sequence: Int
        let event: InferenceOutput?
        let result: Value?
        let error: WorkerError?
    }
    private struct ReleaseFailure: Error {}
    private struct WorkerError: Decodable {
        let failure: InferenceFailure

        private enum Keys: CodingKey { case category, detail }
        init(from decoder: Decoder) throws {
            if let name = try? decoder.singleValueContainer().decode(String.self) {
                failure = .backendFailed(name)
                return
            }
            let values = try decoder.container(keyedBy: Keys.self)
            let detail = try values.decode(String.self, forKey: .detail)
            guard !detail.isEmpty, detail.utf8.count <= 16_384 else {
                throw InferenceFailure.backendFailed("Invalid engine diagnostic")
            }
            switch try values.decode(String.self, forKey: .category) {
            case "inputIntegrityChanged": failure = .inputIntegrityChanged(detail)
            case "execution": failure = .backendFailed(detail)
            default: throw InferenceFailure.backendFailed("Unknown engine diagnostic")
            }
        }
    }

    public func inspect(_ model: ModelReference, residency: EngineResidency,
                        declaration: EngineDeclaration) async throws -> EngineInspection {
        try await call("inspect", declaration, Probe(model: model, residency: residency))
    }

    public func estimate(_ job: EngineJob, declaration: EngineDeclaration) async throws -> [EngineEstimate] {
        try await call("estimate", declaration, job)
    }

    public func prepare(_ request: EnginePreparation, declaration: EngineDeclaration,
                        emit: @escaping EngineEmitter) async throws -> EngineInspection {
        try await withLease(preparing: true) {
            try await call("prepare", declaration, request) { event in
                try EngineJob.validate(event, running: nil)
                try await emit(event)
            }
        }
    }

    public func run(_ job: EngineJob, declaration: EngineDeclaration,
                    emit: @escaping EngineEmitter) async throws -> InferenceResult {
        let result: InferenceResult = try await withLease(preparing: false) {
            try await call("run", declaration, job) { event in
                try EngineJob.validate(event, running: job)
                try await emit(event)
            }
        }
        try job.validate(result)
        return result
    }

    private func withLease<T: Sendable>(preparing: Bool, _ work: () async throws -> T) async throws -> T {
        let permit = UUID()
        try await MLXExecutionLease.shared.acquire(permit, preparingModel: preparing)
        do {
            let result = try await work()
            await MLXExecutionLease.shared.relinquish(permit)
            return result
        } catch {
            // A group that might still compute must block every runtime sharing this GPU.
            if case InferenceFailure.resourceCleanupUnconfirmed = error { throw error }
            await MLXExecutionLease.shared.relinquish(permit)
            throw error
        }
    }

    // Each worker calls release before publishing its result. An interrupted worker
    // cannot outlive call(): failure to prove this closes runtime admission.
    public func release() async {}

    package static func signedHost() throws -> URL {
        guard let host = Bundle.module.url(forResource: "d-engine-host", withExtension: "py") else {
            throw InferenceFailure.backendFailed("Missing signed process host")
        }
        return host
    }

    /// Adapters retaining a compute lease through native postprocessing also
    /// use this transport. They release it only after postprocessing and drain.
    package func call<Payload: Encodable, Result: Decodable & Sendable>(
        _ action: String, _ spec: EngineDeclaration, _ value: Payload, record: URL? = nil,
        maximumStreamBytes: Int = .max, maximumMessageBytes: Int = 32 * 1024 * 1024,
        _ emit: EngineEmitter? = nil
    ) async throws -> Result {
        try Task.checkCancellation()
        let id = UUID()
        let data = try JSONEncoder().encode(Input(id: id, action: action, declaration: spec, payload: value))
        if let record { try AudioFileSystem.writeExclusive(data, to: record) }
        let (bytes, continuation) = AsyncThrowingStream<Data, any Error>.makeStream(bufferingPolicy: .bufferingOldest(256))
        let channel = OwnedEngineProcess.Channel(input: data) { block in
            if case .enqueued = continuation.yield(block) { return true }
            continuation.finish(throwing: InferenceFailure.consumerTooSlow)
            return false
        }
        let process = OwnedEngineProcess(executable: interpreter,
            arguments: ["-I", "-B", host.path, implementation.path], environment: environment,
            currentDirectory: workspace, timeoutSeconds: timeout, cancellationGraceSeconds: grace, channel: channel)
        let transport = Task {
            defer { continuation.finish() }
            return try await process.run()
        }
        // Cancellation ends delivery and asks the process to stop. Keep reading its
        // sequenced stream until EOF, including any final input-integrity fault.
        // A cancelled AsyncThrowingStream iterator itself would silently drop it.
        // Never make protocol reads await the UI. On backpressure stop the
        // producer, drain its remaining diagnostics, then join both tasks.
        let (events, sink) = AsyncStream<InferenceOutput>.makeStream(bufferingPolicy: .bufferingOldest(256))
        let delivery = Task<Void, Error> {
            do {
                for await event in events {
                    try Task.checkCancellation()
                    guard let emit else { throw InferenceFailure.backendFailed("Unexpected engine output") }
                    try await emit(event)
                }
            } catch {
                transport.cancel()
                throw error
            }
        }
        let reader = Task<Result, Error> {
            var received: Result?
            var failure: (any Error)?
            var sequence = 0
            var pending = Data(), remaining = maximumStreamBytes
            do {
                for try await block in bytes {
                    guard block.count <= remaining else { throw InferenceFailure.backendFailed("Engine stream exceeds limit") }
                    remaining -= block.count
                    var remainder = block[...]
                    while !remainder.isEmpty {
                        let end = remainder.firstIndex(of: 10) ?? remainder.endIndex
                        pending.append(remainder[..<end])
                        guard pending.count <= min(32 * 1024 * 1024, maximumMessageBytes) else {
                            throw InferenceFailure.backendFailed("Oversize d-engine/1 message")
                        }
                        if end == remainder.endIndex { break }
                        remainder = remainder[(end + 1)...]
                        let item = try JSONDecoder().decode(Message<Result>.self, from: pending)
                        pending.removeAll(keepingCapacity: true)
                        guard item.protocol == "d-engine/1", item.id == id, item.sequence == sequence,
                              received == nil else { throw InferenceFailure.backendFailed("Unexpected d-engine/1 event") }
                        sequence += 1
                        switch (item.event, item.result, item.error) {
                        case (.some(let event), nil, nil):
                            if !transport.isCancelled, case .dropped = sink.yield(event) {
                                failure = InferenceFailure.consumerTooSlow
                                transport.cancel()
                                delivery.cancel()
                            }
                        case (nil, .some(let terminal), nil): received = terminal
                        case (nil, nil, .some(let reason)):
                            if case .inputIntegrityChanged = reason.failure { throw reason.failure }
                            throw failure ?? reason.failure
                        default: throw InferenceFailure.backendFailed("Ambiguous d-engine/1 event")
                        }
                    }
                }
            } catch {
                failure = error
                transport.cancel()
            }
            sink.finish()
            let drained = await transport.result
            let delivered = await delivery.result
            let status = try drained.get()
            guard status.fullyDrained else {
                throw InferenceFailure.resourceCleanupUnconfirmed("Engine process group did not drain")
            }
            if let issue = failure as? InferenceFailure, case .inputIntegrityChanged(let detail) = issue {
                if status.exitCode == 75 {
                    throw InferenceFailure.inputIntegrityChanged(detail + "; engine release also failed")
                }
                throw issue
            }
            if status.exitCode == 75 { throw ReleaseFailure() }
            if status.reason == .timedOut { throw InferenceFailure.backendFailed("Engine timed out") }
            // A rejected event initiates the stop. Its cause outranks the child's
            // ordinary interruption reply, but not an integrity or release fault.
            if let issue = failure as? InferenceFailure, issue == .consumerTooSlow { throw issue }
            try delivered.get()
            if let failure { throw failure }
            if status.reason == .cancelled { throw CancellationError() }
            guard status.reason == .exited, status.exitCode == 0, pending.isEmpty, let received else {
                throw InferenceFailure.backendFailed("Incomplete d-engine/1 reply (\(status.reason.rawValue))")
            }
            if let record {
                let (current, _) = try AudioFileSystem.readRegularFile(record, label: "engine request",
                                                                     maximumBytes: UInt64(data.count))
                guard current == data else { throw InferenceFailure.inputIntegrityChanged("Changed engine request") }
            }
            return received
        }
        return try await withTaskCancellationHandler {
            do {
                let value = try await reader.value
                try Task.checkCancellation()
                return value
            } catch {
                if case InferenceFailure.inputIntegrityChanged = error { throw error }
                if case InferenceFailure.resourceCleanupUnconfirmed = error { throw error }
                if error is ReleaseFailure { throw InferenceFailure.backendFailed("Engine release failed") }
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            transport.cancel()
            delivery.cancel()
        }
    }
}
