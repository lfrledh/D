import DInference
import Foundation
import Observation

@MainActor @Observable
public final class TextDraftSession {
    public private(set) var document: TextDraftDocument
    public private(set) var candidate: TextRewriteCandidate?
    public private(set) var executionRecord: InferenceExecutionRecord?
    public private(set) var partialText = ""
    public private(set) var isRunning = false
    /// Immutable admitted selection shared by every presentation of this session.
    public private(set) var runningSelection: TextRewriteSelection?
    public private(set) var isCancelling = false
    public private(set) var errorMessage: String?

    // A failed validation can still be published as a recoverable partial result.
    @ObservationIgnored private(set) var rejectedRewrite: (InferenceRequest, InferenceResult)?
    private let engine: any InferenceEngine
    private let backendID: String
    private var activeRun: InferenceRun?
    private var activeOperationID: UUID?
    public var activeRequestID: UUID? { activeOperationID }
    private var cancellationRequested = false
    private var cancellationSent = false
    private var completionWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    private var undoRecord: UndoRecord?

    private struct UndoRecord {
        let acceptedDocument: TextDraftDocument
        let previousText: String
    }

    public init(document: TextDraftDocument, engine: any InferenceEngine, backendID: String) {
        self.document = document
        self.engine = engine
        self.backendID = backendID
    }

    public var canAcceptCandidate: Bool {
        guard let candidate,
              candidate.selection.documentID == document.id,
              candidate.selection.documentRevision == document.revision,
              let range = candidate.selection.range(in: document.text) else { return false }
        return String(document.text[range]) == candidate.selection.selectedText
    }

    public func selection(inUTF16 range: NSRange) throws -> TextRewriteSelection {
        try TextRewriteSelection(document: document, range: range)
    }

    func synchronizeCommitted(_ value: TextDraftDocument, expectedRevision: UUID) -> Bool {
        guard !isRunning, value.id == document.id, document.revision == expectedRevision else { return false }
        document = value; undoRecord = nil
        return true
    }

    public func editText(_ text: String) throws {
        try TextDraftDocument.validate(text)
        guard !text.utf8.elementsEqual(document.text.utf8) else { return }
        document = try TextDraftDocument(id: document.id, text: text,
                                         generationSettings: document.generationSettings)
        undoRecord = nil
    }

    public func updateGenerationSettings(_ settings: TextGenerationSettings) throws {
        guard settings != document.generationSettings else { return }
        document = try TextDraftDocument(id: document.id, text: document.text, generationSettings: settings)
        undoRecord = nil
    }

    public func requestRewrite(selection: TextRewriteSelection, instruction: String,
                               model: ModelReference, maxTokens: Int? = nil,
                               temperature: Float = 0.7, topP: Float = 0.95,
                               loadingStrategy: TextLoadingStrategy? = .resident,
                               memoryBudgetBytes: UInt64? = nil,
                               loadingSelection: InferenceLoadingSelection? = .automatic) async throws {
        guard !isRunning else { throw TextDraftError.alreadyRunning }
        guard selection.documentID == document.id,
              selection.documentRevision == document.revision,
              let range = selection.range(in: document.text),
              String(document.text[range]) == selection.selectedText else {
            throw TextDraftError.invalidSelection
        }
        let settings = document.generationSettings
        let textRequest = TextRequest(
            prompt: "Rewrite the selected passage according to the instruction. Return only the replacement text.\n\nInstruction:\n\(instruction)\n\nSelected passage:\n\(selection.selectedText)",
            maxTokens: maxTokens ?? settings.maximumOutputTokens,
            temperature: temperature,
            topP: topP,
            execution: TextExecutionSelection(profile: settings.profile,
                                              maximumPromptTokens: settings.maximumPromptTokens),
            loadingStrategy: loadingStrategy)
        let request = try InferenceRequest.freeze(model: model, input: .text(textRequest),
            memoryBudgetBytes: memoryBudgetBytes, loadingSelection: loadingSelection)

        candidate = nil
        executionRecord = nil
        rejectedRewrite = nil
        partialText = ""
        errorMessage = nil
        runningSelection = selection
        isRunning = true
        isCancelling = false
        cancellationRequested = false
        cancellationSent = false
        activeOperationID = request.id

        do {
            let run = try await engine.submit(request, backendID: backendID)
            activeRun = run
            if Task.isCancelled { cancellationRequested = true }
            if cancellationRequested { await cancelRunIfNeeded(run, operationID: request.id) }

            var replacement = ""
            var localError: TextDraftError?
            var streamCancelled = false
            do {
                for try await output in run.events {
                    if cancellationRequested || Task.isCancelled {
                        cancellationRequested = true
                        await cancelRunIfNeeded(run, operationID: request.id)
                        continue
                    }
                    if localError != nil {
                        await cancelRunIfNeeded(run, operationID: request.id)
                        continue
                    }
                    guard let delta = output.safeTextDelta else {
                        localError = .nonTextOutput
                        await cancelRunIfNeeded(run, operationID: request.id)
                        continue
                    }
                    replacement.append(delta)
                    guard replacement.utf8.count <= TextDraftDocument.maximumUTF8Bytes else {
                        localError = .replacementTooLarge
                        await cancelRunIfNeeded(run, operationID: request.id)
                        continue
                    }
                    partialText = replacement
                }
            } catch {
                if error is CancellationError {
                    streamCancelled = true
                } else if !cancellationRequested && !Task.isCancelled {
                    let presentation = DIssue.presentation(for: error)
                    localError = .inferenceFailed(error.localizedDescription, presentationCode: presentation?.code,
                        arguments: presentation?.arguments ?? ["domain": (error as NSError).domain, "systemCode": String((error as NSError).code)])
                    await cancelRunIfNeeded(run, operationID: request.id)
                }
            }

            if Task.isCancelled { cancellationRequested = true }
            if cancellationRequested { await cancelRunIfNeeded(run, operationID: request.id) }
            let outcome = await withTaskCancellationHandler(operation: {
                await run.outcome()
            }, onCancel: { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.requestCancellation(operationID: request.id)
                }
            })
            executionRecord = await run.executionRecord()
            let wasCancelled = cancellationRequested || Task.isCancelled
            activeRun = nil
            finishRun(operationID: request.id)

            if case .failed(let failure) = outcome {
                switch failure {
                case .inputIntegrityChanged, .resourceCleanupUnconfirmed: throw failure
                default: break
                }
            }
            if wasCancelled || streamCancelled { throw CancellationError() }
            if let localError { throw localError }
            switch outcome {
            case .completed(let result):
                // Legacy text-only engines report termination in metadata. A
                // structured response must agree with both the stream and metadata.
                let stop = result.metadata["stopReason"]
                let response = result.textResponse
                let validResponse = response.map {
                    $0.finishReason == .stop && $0.toolCalls.isEmpty && $0.finalText == replacement
                } ?? true
                guard !replacement.isEmpty || response != nil else { throw TextDraftError.emptyReplacement }
                guard validResponse, stop == "stop" || (stop == nil && response != nil),
                      !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    rejectedRewrite = (request, result)
                    throw TextDraftError.noAcceptableCandidate
                }
                candidate = TextRewriteCandidate(runID: run.id, selection: selection,
                                                 replacement: replacement, request: request, result: result, backendID: backendID,
                                                 executionRecord: executionRecord)
            case .cancelled:
                throw CancellationError()
            case .failed(let failure):
                throw TextDraftError.inferenceFailed(failure.localizedDescription, presentationCode: DIssue.presentation(for: failure)?.code, arguments: DIssue.presentation(for: failure)?.arguments ?? [:])
            }
        } catch {
            if activeRun == nil { finishRun(operationID: request.id) }
            if !(error is CancellationError) { errorMessage = error.localizedDescription }
            throw error
        }
    }

    public func cancel() async {
        guard isRunning, let operationID = activeOperationID else { return }
        await requestCancellation(operationID: operationID)
        await waitForRunCompletion(operationID: operationID)
    }

    public func acceptCandidate() throws {
        guard let candidate, canAcceptCandidate,
              let range = candidate.selection.range(in: document.text) else {
            throw TextDraftError.noAcceptableCandidate
        }
        let previousText = document.text
        var updated = document.text
        updated.replaceSubrange(range, with: candidate.replacement)
        try TextDraftDocument.validate(updated)
        let accepted = try TextDraftDocument(id: document.id, text: updated,
                                             generationSettings: document.generationSettings)
        document = accepted
        undoRecord = UndoRecord(acceptedDocument: accepted, previousText: previousText)
        self.candidate = nil
    }

    public func rejectCandidate() {
        candidate = nil
        partialText = ""
    }

    func rememberPrior(_ previousText: String) {
        undoRecord = UndoRecord(acceptedDocument: document, previousText: previousText)
    }

    public func undoAcceptedRewrite() throws {
        guard let undoRecord, undoRecord.acceptedDocument.revision == document.revision else {
            throw TextDraftError.noUndoAvailable
        }
        document = try TextDraftDocument(id: document.id, text: undoRecord.previousText,
                                         generationSettings: document.generationSettings)
        self.undoRecord = nil
    }

    private func cancelRunIfNeeded(_ run: InferenceRun, operationID: UUID) async {
        guard activeOperationID == operationID, run.id == operationID, !cancellationSent else { return }
        cancellationSent = true
        isCancelling = true
        await run.cancel()
    }

    private func requestCancellation(operationID: UUID) async {
        guard activeOperationID == operationID else { return }
        cancellationRequested = true
        isCancelling = true
        if let activeRun { await cancelRunIfNeeded(activeRun, operationID: operationID) }
    }

    private func waitForRunCompletion(operationID: UUID) async {
        guard activeOperationID == operationID else { return }
        await withCheckedContinuation { completionWaiters[operationID, default: []].append($0) }
    }

    private func finishRun(operationID: UUID) {
        guard activeOperationID == operationID else { return }
        isRunning = false
        runningSelection = nil
        isCancelling = false
        cancellationRequested = false
        cancellationSent = false
        activeOperationID = nil
        completionWaiters.removeValue(forKey: operationID)?.forEach { $0.resume() }
    }
}
