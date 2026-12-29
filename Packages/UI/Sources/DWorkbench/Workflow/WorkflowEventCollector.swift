import DInference
import Foundation

/// Owns authoritative deltas away from MainActor. The display pulls a cumulative
/// snapshot, never a lossy token stream; only one latest snapshot is retained.
actor WorkflowEventCollector {
    // Leading template whitespace and invisible controls alone do not start
    // a display channel. Never trim or rewrite the authoritative response.
    static func hasVisibleText(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let properties = scalar.properties
            return !properties.isWhitespace && !properties.isDefaultIgnorableCodePoint &&
                properties.generalCategory != .control && properties.generalCategory != .format
        }
    }

    struct Snapshot: Sendable {
        let revision: Int
        let reasoningRevision: Int
        let text: String
        let progress: WorkflowProgressMessage?
        let deltaCount: Int
        let byteCount: Int
        let partialResponse: TextResponse?
        var thoughtPreview: String? {
            guard let value = partialResponse?.reasoningText,
                  WorkflowEventCollector.hasVisibleText(value) else { return nil }
            return value
        }
    }
    private let maximumBytes: Int
    private var text = ""
    private var byteCount = 0
    private var deltaCount = 0
    private var revision = 0
    private var reasoningRevision = 0
    private var progress: WorkflowProgressMessage?
    private var raw = ""
    private var reasoning = ""
    private var hasPartial = false
    private var retainedChannelBytes = 0

    // A split response retains its raw stream and the two display channels.
    // The response-file budget applies even when the user disables thinking.
    init(separateChannels: Bool) {
        self.maximumBytes = separateChannels ? WorkflowTextResponseFile.maximumBytes : 1_048_576
    }

    init(maximumBytes: Int) { self.maximumBytes = maximumBytes }

    func consume(_ run: InferenceRun,
                 onVideo: (@MainActor @Sendable (WorkflowProgressMessage) -> Void)? = nil) async -> (any Error)? {
        do {
            for try await event in run.events {
                switch event {
                case .textDelta(let delta):
                    let bytes = delta.utf8.count
                    guard bytes <= maximumBytes - retainedChannelBytes - byteCount else {
                        throw DIssue(code: "workflow.issue.textOutputBudget")
                    }
                    byteCount += bytes; deltaCount += 1
                    text += delta; revision += 1
                case .textPartial(let rawDelta, let thoughtDelta, let bodyDelta):
                    // Validate the whole event before changing any channel. Only
                    // deltas are queued; no cumulative copies accumulate in flight.
                    let bytes = rawDelta.utf8.count + thoughtDelta.utf8.count + bodyDelta.utf8.count
                    guard bytes <= maximumBytes - retainedChannelBytes - byteCount else {
                        throw DIssue(code: "workflow.issue.textOutputBudget")
                    }
                    raw += rawDelta; reasoning += thoughtDelta; text += bodyDelta
                    retainedChannelBytes += rawDelta.utf8.count + thoughtDelta.utf8.count
                    byteCount += bodyDelta.utf8.count
                    hasPartial = true
                    if !thoughtDelta.isEmpty { reasoningRevision += 1 }
                    if !bodyDelta.isEmpty { deltaCount += 1; revision += 1 }
                case .progress(let completed, let total):
                    guard let steps = WorkflowProgressMessage(completed: completed, total: total) else { continue }
                    if let onVideo {
                        await onVideo(steps)
                    } else {
                        progress = steps
                        revision += 1
                    }
                case .videoPhase(let phase):
                    guard let onVideo else { continue }
                    switch phase {
                    case .loading: await onVideo(.init("videoLoading"))
                    case .decoding: await onVideo(.init("videoDecoding"))
                    case .writing: await onVideo(.init("videoWriting"))
                    }
                default: break
                }
            }
            return nil
        } catch InferenceFailure.memoryPressureStopped {
            // This terminal event is sent after backend release. Calling cancel again
            // would revoke the user's sealed option to retry with low memory.
            return InferenceFailure.memoryPressureStopped
        } catch {
            await run.cancel()
            return error
        }
    }

    func snapshot() -> Snapshot {
        Snapshot(revision: revision, reasoningRevision: reasoningRevision, text: text, progress: progress,
                 deltaCount: deltaCount, byteCount: byteCount,
                 partialResponse: hasPartial ? .init(rawText: raw,
                     reasoningText: reasoning.isEmpty ? nil : reasoning,
                     finalText: text.isEmpty ? nil : text, finishReason: .incomplete) : nil)
    }
}
