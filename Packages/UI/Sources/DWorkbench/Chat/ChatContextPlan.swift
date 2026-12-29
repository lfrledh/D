import DInference
import Foundation

/// A value-only plan. The caller validates asset access and the model's token budget.
public struct ChatContextPlan: Sendable, Equatable {
    public let messagesJSON: String
    public let images: [WorkflowAssetReference]
    public let videos: [WorkflowAssetReference]
    /// A template-aware estimate, not a tokenizer result.
    public let estimatedTokens: Int
    public var memoryUses: [ChatMemoryUse] = []
    public internal(set) var summaryUses: [ChatContextSummary] = []

    // Plans never emit tool calls. A snapshot containing them cannot round-trip
    // through this shape and therefore uses the full estimate.
    private struct FormMessage: Codable {
        let role: String
        let parts: [FormPart]
        let reasoningContent: String?
    }
    private struct FormPart: Codable {
        let type: String
        let text: String?
        let index: Int?
    }

    public static func build(path: [ChatMessage], attempts: [ChatAttempt], prompt: String,
                             attachments: [ChatAttachment], system: String,
                             adopted: [UUID: String] = [:], excluded: Set<UUID> = [],
                             knowledgeExcerpts: [ChatKnowledgeExcerpt] = [], automaticSearch: ChatAutomaticSearch? = nil,
                             configuration: WorkflowNode? = nil) throws -> Self {
        let pathIDs = Set(path.map(\.id))
        let assistantIDs: Set<UUID> = adopted.isEmpty ? [] : Set(path.lazy.filter { $0.role == .assistant }.map(\.id))
        guard pathIDs.count == path.count, Set(attempts.map(\.id)).count == attempts.count,
              excluded.isSubset(of: pathIDs), Set(adopted.keys).isDisjoint(with: excluded),
              adopted.keys.allSatisfy({ id in
                  assistantIDs.contains(id) &&
                  !(adopted[id]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
              }) else { throw DIssue(code: "chat.error.invalidContextSelection") }
        let byAttempt = Dictionary(uniqueKeysWithValues: attempts.map { ($0.id, $0) })
        var messages: [FormMessage] = []
        var images: [WorkflowAssetReference] = []
        var videos: [WorkflowAssetReference] = []
        if !system.isEmpty {
            messages.append(.init(role: "system", parts: [.init(type: "text", text: system, index: nil)],
                                  reasoningContent: nil))
        }
        let selected = path.filter { !excluded.contains($0.id) }
        for entry in selected {
            var parts: [FormPart] = []
            var reasoning: String?
            if entry.role == .user {
                try appendUserParts(entry.attachments, text: entry.text, to: &parts,
                                    images: &images, videos: &videos, excerpts: entry.knowledgeExcerpts ?? [])
            } else if entry.importedSource != nil {
                try entry.importedSource?.validate()
                guard entry.attemptID == nil else { throw DIssue("Imported text has conflicting execution provenance.", code: "chat.error.importProvenance") }
                parts.append(.init(type: "text", text: adopted[entry.id] ?? entry.text, index: nil))
            } else {
                guard let attemptID = entry.attemptID, let attempt = byAttempt[attemptID],
                      attempt.assistantMessageID == entry.id else {
                    throw DIssue(code: "chat.error.unfinishedPath")
                }
                // A structured local proposal has no assistant text to send to the next turn.
                if adopted[entry.id] == nil, attempt.savedMediaProposal != nil { continue }
                guard attempt.permitsAnswerUse || attempt.stoppedBody != nil else {
                    throw DIssue(code: "chat.error.unfinishedPath")
                }
                let selectedText: String
                if let replacement = adopted[entry.id] {
                    guard attempt.permitsAnswerUse else {
                        throw DIssue(code: "chat.error.unfinishedPath")
                    }
                    selectedText = replacement
                } else if let body = attempt.stoppedBody {
                    if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                    selectedText = body
                } else {
                    // Keep the failed/cancelled attempt in history, but an attempt that
                    // produced nothing has no answer for the user to adopt into context.
                    if (attempt.status == .cancelled || attempt.status == .failed),
                       entry.text.isEmpty, attempt.rawText.isEmpty,
                       attempt.response == nil, attempt.output == nil,
                       entry.attachments.isEmpty, (entry.knowledgeExcerpts ?? []).isEmpty {
                        continue
                    }
                    guard attempt.status == .completed,
                          let final = attempt.response?.finalText, !final.isEmpty else {
                        throw DIssue(code: "chat.error.adoptPartial")
                    }
                    selectedText = final
                    // A text-only module consumes the adopted answer, never a
                    // previous provider’s private reasoning channel.
                    if configuration.flatMap({ CompiledTextRegistration.operation($0.operationID) }) == nil {
                        reasoning = attempt.response?.reasoningText
                    }
                }
                parts.append(.init(type: "text", text: selectedText, index: nil))
            }
            messages.append(.init(role: entry.role.rawValue, parts: parts,
                                  reasoningContent: reasoning))
        }
        var promptParts: [FormPart] = []
        try appendUserParts(attachments, text: prompt, to: &promptParts,
                            images: &images, videos: &videos, excerpts: knowledgeExcerpts)
        if let notice = automaticSearch?.requestNotice {
            promptParts.append(.init(type: "text", text: notice, index: nil))
        }
        messages.append(.init(role: "user", parts: promptParts, reasoningContent: nil))
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(messages)
        return .init(messagesJSON: String(decoding: bytes, as: UTF8.self), images: images,
                     videos: videos, estimatedTokens: estimate(bytes.count, messages: messages, node: configuration,
                         imageCount: images.count, videoCount: videos.count))
    }

    /// Comparison and inspection use the exact frozen inputs with their own selected template.
    static func estimate(_ snapshot: String, node: WorkflowNode, imageCount: Int, videoCount: Int) -> Int {
        let count = snapshot.utf8.count
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if canProject(node),
           let messages = try? JSONDecoder().decode([FormMessage].self, from: Data(snapshot.utf8)),
           let canonical = try? encoder.encode(messages), canonical.elementsEqual(snapshot.utf8) {
            return estimate(count, messages: messages, node: node, imageCount: imageCount, videoCount: videoCount)
        }
        return estimate(count, messages: [], node: node, imageCount: imageCount, videoCount: videoCount)
    }

    private static func canProject(_ node: WorkflowNode?) -> Bool {
        guard let node, let definition = WorkflowRegistry.standard.operation(node.operationID)?.definition else {
            return false
        }
        return definition.version == node.definitionVersion && definition.skipsPriorReasoningForNewQuery &&
            (node.parameters["chatTemplateOverride"]?.string ?? "").isEmpty &&
            (node.parameters["preserveThinking"]?.string ?? "model") == "model" &&
            (node.parameters["toolsJSON"]?.string ?? "").isEmpty
    }

    private static func estimate(_ count: Int, messages: [FormMessage], node: WorkflowNode?,
                                 imageCount: Int, videoCount: Int) -> Int {
        let media = imageCount * 1024 + videoCount * 4096
        guard canProject(node), let last = messages.last, last.role == "user",
              !last.parts.compactMap(\.text).joined().contains("<tool_response>"),
              messages.allSatisfy({ ["user", "assistant", "system"].contains($0.role) &&
                  ($0.role == "assistant" || $0.reasoningContent == nil) }) else {
            return (count + 2) / 3 + media
        }
        // The pinned template renders role and content, not JSON keys, escapes
        // or prior reasoning. Allow two boundary tokens and two newlines per
        // turn, plus an assistant generation prefix including thinking markers.
        var tokens = media + 12
        for message in messages {
            tokens += 4 + (message.role.utf8.count + 2) / 3
            for part in message.parts {
                if let text = part.text { tokens += (text.utf8.count + 2) / 3 }
            }
        }
        return tokens
    }

    private static func appendUserParts(_ attachments: [ChatAttachment], text: String,
                                        to parts: inout [FormPart],
                                        images: inout [WorkflowAssetReference],
                                        videos: inout [WorkflowAssetReference],
                                        excerpts: [ChatKnowledgeExcerpt]) throws {
        for excerpt in excerpts {
            try excerpt.validate()
            parts.append(.init(type: "text", text: excerpt.promptText, index: nil))
        }
        for item in attachments where item.sourceOnly != true {
            switch item.reference.kind {
            case .text, .document:
                guard let snapshot = item.textSnapshot else { throw DIssue(code: "chat.error.missingTextSnapshot") }
                parts.append(.init(type: "text", text: "[Source material: \(item.name)]\n\(snapshot)\n[/Source material]", index: nil))
            case .image:
                parts.append(.init(type: "image", text: nil, index: images.count)); images.append(item.reference)
            case .video:
                parts.append(.init(type: "video", text: nil, index: videos.count)); videos.append(item.reference)
            default: throw DIssue(code: "chat.error.unsupportedContextAttachment")
            }
        }
        parts.append(.init(type: "text", text: text, index: nil))
    }
}
