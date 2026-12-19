import DInference
import Foundation

/// A value-only plan. The caller validates asset access and the model's token budget.
public struct ChatContextPlan: Sendable, Equatable {
    public let messagesJSON: String
    public let images: [WorkflowAssetReference]
    public let videos: [WorkflowAssetReference]
    /// The existing conservative byte estimate, not a tokenizer result.
    public let estimatedTokens: Int
    public var memoryUses: [ChatMemoryUse] = []
    public internal(set) var summaryUses: [ChatContextSummary] = []

    private struct FormMessage: Codable {
        let role: String
        let parts: [FormPart]
        let reasoningContent: String?
        let toolCalls: [TextToolCall]?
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
        guard pathIDs.count == path.count, Set(attempts.map(\.id)).count == attempts.count,
              excluded.isSubset(of: pathIDs), Set(adopted.keys).isDisjoint(with: excluded),
              adopted.keys.allSatisfy({ id in
                  path.contains { $0.id == id && $0.role == .assistant } &&
                  !(adopted[id]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
              }) else { throw WorkflowIssue("上下文选择含未知、重复或无效的消息身份。", code: "chat.error.invalidContextSelection") }
        let byAttempt = Dictionary(uniqueKeysWithValues: attempts.map { ($0.id, $0) })
        var messages: [FormMessage] = []
        var images: [WorkflowAssetReference] = []
        var videos: [WorkflowAssetReference] = []
        if !system.isEmpty {
            messages.append(.init(role: "system", parts: [.init(type: "text", text: system, index: nil)],
                                  reasoningContent: nil, toolCalls: nil))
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
                guard entry.attemptID == nil else { throw WorkflowIssue("Imported text has conflicting execution provenance.", code: "chat.error.importProvenance") }
                parts.append(.init(type: "text", text: adopted[entry.id] ?? entry.text, index: nil))
            } else {
                guard let attemptID = entry.attemptID, let attempt = byAttempt[attemptID],
                      attempt.assistantMessageID == entry.id,
                      attempt.permitsAnswerUse else {
                    throw WorkflowIssue("所选路径含未完成或待处理工具调用。", code: "chat.error.unfinishedPath")
                }
                let selectedText: String
                if let replacement = adopted[entry.id] {
                    selectedText = replacement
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
                        throw WorkflowIssue("部分回答须显式采用后才能进入上下文。", code: "chat.error.adoptPartial")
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
                                  reasoningContent: reasoning, toolCalls: nil))
        }
        var promptParts: [FormPart] = []
        try appendUserParts(attachments, text: prompt, to: &promptParts,
                            images: &images, videos: &videos, excerpts: knowledgeExcerpts)
        if let notice = automaticSearch?.requestNotice {
            promptParts.append(.init(type: "text", text: notice, index: nil))
        }
        messages.append(.init(role: "user", parts: promptParts, reasoningContent: nil, toolCalls: nil))
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(messages)
        guard bytes.count <= 1_048_576 else {
            throw WorkflowIssue("完整聊天消息超过1MiB；请显式开启新会话或分叉较短路径。", code: "chat.error.contextTooLarge")
        }
        return .init(messagesJSON: String(decoding: bytes, as: UTF8.self), images: images,
                     videos: videos, estimatedTokens: estimate(bytes.count, messages: messages, node: configuration,
                         imageCount: images.count, videoCount: videos.count))
    }

    /// Comparison and inspection use the exact frozen inputs with their own selected template.
    static func estimate(_ snapshot: String, node: WorkflowNode, imageCount: Int, videoCount: Int) -> Int {
        let count = snapshot.utf8.count
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if count <= 1_048_576, snapshot.contains("reasoningContent"),
           let messages = try? JSONDecoder().decode([FormMessage].self, from: Data(snapshot.utf8)),
           let canonical = try? encoder.encode(messages), canonical.elementsEqual(snapshot.utf8) {
            return estimate(count, messages: messages, node: node, imageCount: imageCount, videoCount: videoCount)
        }
        return estimate(count, messages: [], node: node, imageCount: imageCount, videoCount: videoCount)
    }

    private static func estimate(_ count: Int, messages: [FormMessage], node: WorkflowNode?,
                                 imageCount: Int, videoCount: Int) -> Int {
        var bytes = count
        // Measure a projection only. Keep the full frozen snapshot, media and
        // backend limit checks. Charge custom templates, old or noncanonical
        // snapshots and tool continuations in full.
        if messages.contains(where: { $0.reasoningContent != nil }),
           let node, let definition = WorkflowRegistry.standard.operation(node.operationID)?.definition,
           definition.version == node.definitionVersion, definition.skipsPriorReasoningForNewQuery,
           (node.parameters["chatTemplateOverride"]?.string ?? "").isEmpty,
           (node.parameters["preserveThinking"]?.string ?? "model") == "model",
           (node.parameters["toolsJSON"]?.string ?? "").isEmpty,
           let last = messages.last, last.role == "user",
           !last.parts.compactMap(\.text).joined().contains("<tool_response>"),
           messages.allSatisfy({ $0.role != "tool" && $0.toolCalls == nil }) {
            let projected = messages.map { message in
                guard message.role == "assistant" else { return message }
                return FormMessage(role: message.role, parts: message.parts, reasoningContent: nil,
                                   toolCalls: message.toolCalls)
            }
            if let encoded = try? JSONEncoder().encode(projected) { bytes = encoded.count }
        }
        return (bytes + 2) / 3 + imageCount * 1024 + videoCount * 4096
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
                guard let snapshot = item.textSnapshot else { throw WorkflowIssue("文字附件缺少冻结快照。", code: "chat.error.missingTextSnapshot") }
                parts.append(.init(type: "text", text: "[Source material: \(item.name)]\n\(snapshot)\n[/Source material]", index: nil))
            case .image:
                parts.append(.init(type: "image", text: nil, index: images.count)); images.append(item.reference)
            case .video:
                parts.append(.init(type: "video", text: nil, index: videos.count)); videos.append(item.reference)
            default: throw WorkflowIssue("附件类型不能用于文字聊天。", code: "chat.error.unsupportedContextAttachment")
            }
        }
        parts.append(.init(type: "text", text: text, index: nil))
    }
}
