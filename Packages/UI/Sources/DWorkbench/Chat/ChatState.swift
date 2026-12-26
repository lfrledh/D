import DInference
import Foundation

public struct ChatAttachment: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let name: String
    public let reference: WorkflowAssetReference
    /// Exact UTF-8 source material captured when the attachment was admitted.
    public let textSnapshot: String?
    public let documentSnapshot: ChatDocumentSnapshot?
    /// Provenance retained with the draft; content is represented by the editable draft text.
    public let sourceOnly: Bool?
    public init(id: UUID = UUID(), name: String, reference: WorkflowAssetReference, textSnapshot: String? = nil,
                documentSnapshot: ChatDocumentSnapshot? = nil, sourceOnly: Bool? = nil) {
        self.id = id; self.name = name; self.reference = reference; self.textSnapshot = textSnapshot
        self.documentSnapshot = documentSnapshot; self.sourceOnly = sourceOnly
    }
}

/// Imported transcript provenance is not a model execution receipt.
public struct ChatImportedSource: Codable, Sendable, Equatable {
    public let format: String
    public let version: Int
    public let sourceSHA256: String
    public let sourceIndex: Int
    /// Source archive entry; nil for the legacy D role/content wrapper.
    public let conversationIndex: Int?
    public init(format: String, version: Int, sourceSHA256: String, sourceIndex: Int,
                conversationIndex: Int? = nil) {
        self.format = format; self.version = version; self.sourceSHA256 = sourceSHA256
        self.sourceIndex = sourceIndex; self.conversationIndex = conversationIndex
    }
    func validate() throws {
        let wrapper = format == ChatInterchange.sourceFormat && version == ChatInterchange.sourceVersion && conversationIndex == nil
        let external = format == ChatOpenWebUIImport.format && version == ChatOpenWebUIImport.formatVersion &&
            conversationIndex.map { (0..<ChatOpenWebUIImport.maximumConversations).contains($0) } == true
        guard wrapper || external,
              sourceIndex >= 0, sourceIndex < ChatInterchange.maximumMessages,
              sourceSHA256.count == 64, sourceSHA256.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw WorkflowIssue("Invalid imported transcript provenance.", code: "chat.error.invalidImportedProvenance")
        }
    }
}

public struct ChatMessage: Codable, Sendable, Equatable, Identifiable {
    public enum Role: String, Codable, Sendable { case user, assistant }
    public let id: UUID
    public let parentID: UUID?
    public let role: Role
    public let text: String
    public let attachments: [ChatAttachment]
    public let knowledgeExcerpts: [ChatKnowledgeExcerpt]?
    public let attemptID: UUID?
    public let importedSource: ChatImportedSource?
    public init(id: UUID = UUID(), parentID: UUID?, role: Role, text: String,
                attachments: [ChatAttachment] = [], attemptID: UUID? = nil,
                knowledgeExcerpts: [ChatKnowledgeExcerpt]? = nil, importedSource: ChatImportedSource? = nil) {
        self.id = id; self.parentID = parentID; self.role = role; self.text = text
        self.attachments = attachments; self.attemptID = attemptID
        self.knowledgeExcerpts = knowledgeExcerpts; self.importedSource = importedSource
    }
}

public struct ChatAttempt: Codable, Sendable, Equatable, Identifiable {
    public var languageEnd: WorkflowLanguageEnd? = nil
    public var automaticSearch: ChatAutomaticSearch?
    public var executionRecords: [InferenceExecutionRecord]?
    public enum Status: String, Codable, Sendable { case running, completed, partial, cancelled, failed, interrupted, saving }
    public let id: UUID
    public private(set) var sessionID: UUID
    public let userMessageID: UUID
    public let assistantMessageID: UUID
    private var storedNode: ChatFrozenInput.Node
    private var storedText: ChatFrozenInput.Text
    public var node: WorkflowNode { storedNode.value }
    public var messagesJSON: String { storedText.value }
    var frozenInput: ChatFrozenInput? { storedText.frozen }
    private enum CodingKeys: String, CodingKey {
        case storedNode = "node", storedText = "messagesJSON"
        case languageEnd, automaticSearch, executionRecords, id, sessionID, userMessageID
        case assistantMessageID, inputs, systemPrompt, createdAt, replayedAttemptID, comparisonSourceAttemptID
        case memoryUses, outputFormat, status, rawText, response, output
        case issue, issueCode, issueArguments
    }
    var hasMatchingSnapshot: Bool {
        storedNode.input != nil || storedNode.plain.parameters["messagesJSON"]?.string?.utf8.elementsEqual(storedText.plain.utf8) == true
    }
    var validationNode: WorkflowNode { storedNode.plain }
    func sharing(_ history: ChatFrozenInput?) -> Self {
        var copy = self, n = storedNode.plain
        n.parameters["messagesJSON"] = .text("")
        copy.storedText = .init("", history)
        copy.storedNode = .init(n, history == nil ? nil : copy.storedText)
        return copy
    }
    public let inputs: [String: WorkflowValue]
    public let systemPrompt: String
    public let createdAt: Date
    /// An explicit replay keeps the source attempt immutable; nil also decodes old records.
    public var replayedAttemptID: UUID?
    /// Comparison reuses the frozen input but deliberately changes model/settings.
    public var comparisonSourceAttemptID: UUID?
    public var memoryUses: [ChatMemoryUse]?
    public var outputFormat: ChatOutputFormat?
    public var status: Status
    public var rawText: String
    public var response: TextResponse?
    public var output: WorkflowAssetReference?
    public var issue: String? { didSet { issueCode = nil; issueArguments = nil } }
    public var issueCode: String?
    public var issueArguments: [String: String]?
    /// Forks own their history but must retain every frozen request and terminal fact.
    func rebound(to owner: UUID) -> Self {
        var copy = self
        copy.sessionID = owner
        return copy
    }

    /// Plain legacy transcripts have no structured response. Once a channel
    /// boundary is known, absence of an answer never means "use the raw bytes".
    public var answerBody: String {
        guard let response else { return rawText }
        return response.finalText ?? ""
    }

    /// Only an acknowledged stop with separated channels may continue a turn.
    /// Legacy raw bytes, tool calls and failures do not establish such a boundary.
    var stoppedBody: String? {
        guard status == .partial || status == .cancelled, languageEnd?.cause == .stopped,
              let response, response.toolCalls.isEmpty,
              response.finishReason == .incomplete || response.finishReason == .stop else { return nil }
        return response.finalText ?? ""
    }

    public var permitsAnswerUse: Bool {
        if let stoppedBody { return !stoppedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return permitsSettledAnswerUse
    }

    private var permitsSettledAnswerUse: Bool {
        status != .running && status != .saving && languageEnd?.inspectionOnly != true &&
        languageEnd?.cause != .unknown && response?.toolCalls.isEmpty != false &&
        response?.finishReason != .toolCalls && response?.finishReason != .incomplete
    }

    var settledContentStatus: Status {
        if output != nil, languageEnd?.interrupted != true, let response, response.finishReason == .stop, response.toolCalls.isEmpty { return .completed }
        if !rawText.isEmpty { return .partial }
        return languageEnd?.cause == .stopped ? .cancelled : .failed
    }
    public init(id: UUID = UUID(), sessionID: UUID, userMessageID: UUID, assistantMessageID: UUID,
                node: WorkflowNode, messagesJSON: String, inputs: [String: WorkflowValue],
                systemPrompt: String, createdAt: Date = Date(), status: Status = .running) {
        self.id = id; self.sessionID = sessionID; self.userMessageID = userMessageID
        self.assistantMessageID = assistantMessageID; self.storedNode = .init(node); self.storedText = .init(messagesJSON)
        self.inputs = inputs; self.systemPrompt = systemPrompt; self.createdAt = createdAt
        self.status = status; self.rawText = ""; self.response = nil; self.output = nil; self.issue = nil
    }
}

public struct ChatSession: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var title: String
    public var archived = false
    public var selectedLeafID: UUID?
    public var messages: [ChatMessage] = []
    public var attempts: [ChatAttempt] = []
    public var draft = ""
    public var attachments: [ChatAttachment] = []
    public var configuration: WorkflowNode?
    public var systemPrompt = ""
    /// Copied from an applied preset; later preset edits do not change this session.
    public var selectionInstruction: String?
    public var originSessionID: UUID?
    public var originLeafID: UUID?
    public var contextChoices: ChatContextChoices?
    public var pendingSpeechDraft: ChatAttachment?
    public var contextSummaries: [ChatContextSummary]?
    public var memoryScopes: [ChatMemoryScope]?
    public var webOptions: ChatWebOptions?
    public var outputFormat: ChatOutputFormat?
    public var mcpEndpoint: String?
    public var assistanceOptions: ChatAssistanceOptions?
    public var assistanceExecutions: [ChatAssistanceExecution]?
    public var importLossNotes: [String]?
    public var importLossDetails: [ChatInterchange.Loss]?
    public var toolActivities: [ChatToolActivity]?
    public var artifacts: [ChatArtifactContent]?
    public var knowledgeReranks: [ChatKnowledgeRerank]?
    public var knowledgeScope: [UUID]?
    public var knowledgeExcerpts: [ChatKnowledgeExcerpt]?
    private enum CodingKeys: String, CodingKey {
        case id, title, archived, selectedLeafID, messages, attempts, draft, attachments, configuration
        case systemPrompt, selectionInstruction, originSessionID, originLeafID, contextChoices
        case pendingSpeechDraft, contextSummaries, memoryScopes, webOptions, outputFormat, mcpEndpoint
        case assistanceOptions, assistanceExecutions, importLossNotes, importLossDetails, toolActivities
        case artifacts, knowledgeReranks, knowledgeScope, knowledgeExcerpts
    }

    // The list must not expose a partial transcript, live grants or interrupted
    // work to recovery. Keep the canonical header and references off the wire.
    struct Unreadable: Equatable, Sendable {
        let header: Data
        let pages: [ChatLedger.Ref]
    }
    private(set) var unreadable: Unreadable?
    public var isUnreadable: Bool { unreadable != nil }

    public init(id: UUID = UUID(), title: String = "New conversation") { self.id = id; self.title = title }

    private var listEntry: Self {
        var entry = Self(id: id, title: title)
        entry.archived = archived
        if let choices = contextChoices {
            var visible = ChatContextChoices()
            visible.deletedAt = choices.deletedAt
            visible.tags = choices.tags
            visible.pinned = choices.pinned
            visible.manuallyNamed = choices.manuallyNamed
            entry.contextChoices = visible
        }
        return entry
    }

    func markingUnreadable(pages: [ChatLedger.Ref]) throws -> Self {
        var entry = listEntry
        entry.unreadable = .init(header: try ChatLedger.encoder().encode(self), pages: pages)
        return entry
    }

    /// Only the existing reversible delete/restore action may change the header.
    func preservedHeader() throws -> Self? {
        guard let unreadable else { return nil }
        var original = try JSONDecoder().decode(Self.self, from: unreadable.header)
        if original.contextChoices?.deletedAt != contextChoices?.deletedAt {
            var choices = original.contextChoices ?? .init()
            choices.deletedAt = contextChoices?.deletedAt
            original.contextChoices = choices
        }
        var expected = original.listEntry
        if expected.contextChoices == nil, contextChoices != nil { expected.contextChoices = .init() }
        let encoder = ChatLedger.encoder()
        guard try encoder.encode(self) == encoder.encode(expected) else { throw ChatLedger.corrupt }
        return original
    }

    func sharesTranscript(with other: Self) -> Bool {
        func shared<T>(_ lhs: [T], _ rhs: [T]) -> Bool {
            lhs.count == rhs.count && lhs.withUnsafeBufferPointer { x in
                rhs.withUnsafeBufferPointer { y in x.baseAddress == y.baseAddress }
            }
        }
        return shared(messages, other.messages) && shared(attempts, other.attempts)
            && (assistanceExecutions == nil) == (other.assistanceExecutions == nil)
            && shared(assistanceExecutions ?? [], other.assistanceExecutions ?? [])
    }

    public func path(to leaf: UUID?) throws -> [ChatMessage] {
        guard !isUnreadable else { throw ChatLedger.corrupt }
        guard let leaf else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
        var seen = Set<UUID>(), reversed: [ChatMessage] = [], cursor: UUID? = leaf
        while let id = cursor {
            guard seen.insert(id).inserted, let message = byID[id] else { throw WorkflowIssue("聊天分支引用或循环无效。", code: "chat.error.invalidBranchReferences") }
            reversed.append(message); cursor = message.parentID
        }
        return Array(reversed.reversed())
    }
}

public struct ChatPromptPreset: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public var prompt: String
    public var configuration: WorkflowNode?
    public var selectionInstruction: String?
    public init(id: UUID = UUID(), name: String, prompt: String,
                configuration: WorkflowNode? = nil, selectionInstruction: String? = nil) {
        self.id = id; self.name = name; self.prompt = prompt
        self.configuration = configuration; self.selectionInstruction = selectionInstruction
    }
}

public struct ChatState: Codable, Sendable, Equatable {
    public var storageLimitBytes: Int?
    public var version = 1
    public var revision: UInt64 = 0
    public var selectedSessionID: UUID?
    public var sessions: [ChatSession] = []
    public var presets: [ChatPromptPreset] = []
    public var knowledgeDocuments: [ChatKnowledgeDocument]?
    public var memoryEntries: [ChatMemoryEntry]?
    public init() {}

    public func validate() throws { try validate(reusing: nil) }

    func validate(reusing previous: ChatState?) throws {
        guard version == 1, storageLimitBytes.map({ $0 > 0 }) ?? true, presets.count <= 128,
              Set(sessions.map(\.id)).count == sessions.count,
              Set(presets.map(\.id)).count == presets.count,
              selectedSessionID == nil || sessions.contains(where: { $0.id == selectedSessionID }) else {
            throw WorkflowIssue("聊天记录版本、身份或选中会话无效；原件保持只读。", code: "chat.error.invalidChatArchive")
        }
        for preset in presets {
            // v1 accepted whitespace-only names; preserve old archives on read.
            guard !preset.name.isEmpty,
                  preset.name.utf8.count <= 256, preset.prompt.utf8.count <= 65_536,
                  (preset.selectionInstruction?.utf8.count ?? 0) <= 16_384 else {
                throw WorkflowIssue("聊天提示预设无效；原件保持只读。", code: "chat.error.invalidPresetArchive")
            }
            if let node = preset.configuration { try Self.validateNode(node) }
        }
        let documents = knowledgeDocuments ?? []
        guard documents.count <= 64, Set(documents.map(\.id)).count == documents.count,
              documents.reduce(0, { $0 + ($1.material.textSnapshot?.utf8.count ?? 0) }) <= 8_388_608 else {
            throw WorkflowIssue("资料库容量或身份无效。", code: "chat.error.invalidKnowledgeLibrary")
        }
        for document in documents {
            try Self.validateAttachments([document.material]); _ = try document.extraction()
        }
        let memories = memoryEntries ?? []
        guard memories.count <= 1024, Set(memories.map { "\($0.id):\($0.revision)" }).count == memories.count,
              memories.reduce(0, { $0 + $1.text.utf8.count }) <= 2_097_152 else { throw WorkflowIssue("记忆记录容量或版本身份无效。", code: "chat.error.invalidMemoryArchive") }
        for entry in memories { try entry.validate() }
        let prior = Dictionary(uniqueKeysWithValues: (previous?.sessions ?? []).map { ($0.id, $0) })
        for entry in sessions {
            let session = try entry.preservedHeader() ?? entry
            guard !session.title.isEmpty, session.title.utf8.count <= 512,
                  session.systemPrompt.utf8.count <= 65_536,
                  (session.selectionInstruction?.utf8.count ?? 0) <= 16_384 else {
                throw WorkflowIssue("聊天会话内容或分支身份无效；原件保持只读。", code: "chat.error.invalidConversationArchive")
            }
            if let node = session.configuration { try Self.validateNode(node) }
            let artifacts = session.artifacts ?? []
            guard Set(artifacts.map { "\($0.id):\($0.revision)" }).count == artifacts.count else {
                throw WorkflowIssue("成果版本数量或身份无效。", code: "chat.error.invalidArtifactVersions")
            }
            for artifact in artifacts {
                try artifact.validate()
                guard artifact.sessionID == session.id, artifact.output != nil else {
                    throw WorkflowIssue("成果不属于本会话或未发布。", code: "chat.error.artifactConversationMismatch")
                }
            }
            let reranks = session.knowledgeReranks ?? []
            guard Set(reranks.map(\.id)).count == reranks.count else { throw WorkflowIssue("资料重排记录数量或身份无效。", code: "chat.error.invalidRerankHistory") }
            for record in reranks { try record.validate() }
            try session.outputFormat?.validate()
            try session.assistanceOptions?.validate()
            let assistance = session.assistanceExecutions ?? []
            guard Set(assistance.map(\.id)).count == assistance.count else {
                throw WorkflowIssue("辅助任务历史数量或身份无效。", code: "chat.error.invalidAssistanceHistory")
            }
            for execution in assistance {
                try execution.validate()
                guard execution.record.source.sessionID == session.id else { throw WorkflowIssue("辅助任务来源不属于本会话。", code: "chat.error.assistanceConversationMismatch") }
            }
            if let details = session.importLossDetails {
                guard details.count <= 4096, details.reduce(0, { $0 + $1.byteCount }) <= ChatInterchange.LossBuffer.maximumBytes,
                      details.allSatisfy({ (0...ChatInterchange.maximumMessages).contains($0.count ?? 0) && (0..<ChatInterchange.maximumMessages).contains($0.messageIndex ?? 0) }) else {
                    throw WorkflowIssue("Imported transcript mapping details exceed the supported limit.", code: "chat.error.importMappingDetailsLimit")
                }
            }
            let importNotes = session.importLossNotes ?? []
            guard importNotes.count <= 4096, importNotes.reduce(0, { $0 + $1.utf8.count }) <= 524_288 else {
                throw WorkflowIssue("Imported transcript mapping notes exceed the supported limit.", code: "chat.error.importMappingNotesLimit")
            }
            let activities = session.toolActivities ?? []
            guard Set(activities.map(\.id)).count == activities.count,
                  activities.reduce(0, { $0 + ($1.resultJSON?.utf8.count ?? 0) }) <= 8_388_608 else { throw WorkflowIssue("工具历史超过保存预算。", code: "chat.error.toolHistoryStorageBudget") }
            for activity in activities { try activity.validate() }
            let summaries = session.contextSummaries ?? []
            guard Set(summaries.map { "\($0.id):\($0.revision)" }).count == summaries.count,
                  (session.memoryScopes?.count ?? 0) <= 2 else { throw WorkflowIssue("摘要历史或记忆范围无效。", code: "chat.error.invalidSummaryMemoryScope") }
            for summary in summaries { try summary.validate() }
            if entry.isUnreadable {
                try Self.validateUnresolvedChoices(session.contextChoices)
            } else {
                try session.contextChoices?.validate(messages: session.messages)
            }
            if let endpoint = session.mcpEndpoint { _ = try ChatMCPService.validateEndpoint(endpoint) }
            try Self.validateAttachments(session.attachments)
            if let pending = session.pendingSpeechDraft {
                try Self.validateAttachments([pending])
                guard pending.sourceOnly == true else { throw WorkflowIssue("语音原稿必须是明确的来源引用。", code: "chat.error.speechSourceRequired") }
            }
            if let scope = session.knowledgeScope {
                guard scope.count <= 64, Set(scope).count == scope.count,
                      Set(scope).isSubset(of: Set(documents.map(\.id))) else {
                    throw WorkflowIssue("资料范围引用了未登记的内容。", code: "chat.error.unknownKnowledgeReference")
                }
            }
            try Self.validateExcerpts(session.knowledgeExcerpts)
            if entry.isUnreadable { continue }
            // Only share validation for identical immutable array storage. Header
            // and cross-session constraints above are always validated.
            if let old = prior[session.id], session.selectedLeafID == old.selectedLeafID,
               !old.isUnreadable, session.sharesTranscript(with: old) { continue }
            guard Set(session.messages.map(\.id)).count == session.messages.count,
                  Set(session.attempts.map(\.id)).count == session.attempts.count,
                  session.selectedLeafID == nil || session.messages.contains(where: { $0.id == session.selectedLeafID }) else {
                throw WorkflowIssue("Invalid conversation.", code: "chat.error.invalidConversationArchive")
            }
            let byID = Dictionary(uniqueKeysWithValues: session.messages.map { ($0.id, $0) })
            let attempts = Dictionary(uniqueKeysWithValues: session.attempts.map { ($0.id, $0) })
            var reachesRoot = Set<UUID>()
            for message in session.messages {
                guard message.parentID == nil || byID[message.parentID!] != nil,
                      message.parentID != message.id else { throw WorkflowIssue("聊天消息内容或父项无效。", code: "chat.error.invalidMessageArchive") }
                try message.importedSource?.validate()
                try Self.validateAttachments(message.attachments)
                try Self.validateExcerpts(message.knowledgeExcerpts)
                switch message.role {
                case .user:
                    guard !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          message.attemptID == nil,
                          message.parentID == nil || byID[message.parentID!]?.role == .assistant else {
                        throw WorkflowIssue("用户消息文字或父助手消息无效。", code: "chat.error.invalidUserMessageArchive")
                    }
                case .assistant:
                    if message.importedSource != nil {
                        guard message.attemptID == nil, !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                              message.parentID.flatMap({ byID[$0]?.role }) == .user else {
                            throw WorkflowIssue("Imported assistant text cannot masquerade as a local model attempt.", code: "chat.error.importedAnswerNotLocalRun")
                        }
                        break
                    }
                    guard let attemptID = message.attemptID, let attempt = attempts[attemptID],
                          attempt.assistantMessageID == message.id, attempt.userMessageID == message.parentID,
                          message.parentID.flatMap({ byID[$0]?.role }) == .user else {
                        throw WorkflowIssue("助手消息缺少冻结尝试或父用户消息。", code: "chat.error.missingAssistantAttempt")
                    }
                }
                // Each parent chain is proved once, using the existing index. Preserve
                // the old per-message error order, including parents stored after children.
                var chain = Set<UUID>(), cursor: UUID? = message.id
                while let id = cursor, !reachesRoot.contains(id) {
                    guard chain.insert(id).inserted, let ancestor = byID[id] else {
                        throw WorkflowIssue("聊天分支引用或循环无效。", code: "chat.error.invalidBranchReferences")
                    }
                    cursor = ancestor.parentID
                }
                reachesRoot.formUnion(chain)
            }
            for attempt in session.attempts {
                try attempt.automaticSearch?.validate()
                guard attempt.sessionID == session.id, byID[attempt.userMessageID]?.role == .user,
                      byID[attempt.assistantMessageID]?.role == .assistant,
                      byID[attempt.assistantMessageID]?.attemptID == attempt.id,
                      byID[attempt.assistantMessageID]?.importedSource == nil,
                      attempt.hasMatchingSnapshot,
                      attempt.systemPrompt.utf8.count <= 65_536 else { throw WorkflowIssue("聊天尝试引用或大小无效。", code: "chat.error.invalidAttemptArchive") }
                guard (attempt.memoryUses?.count ?? 0) <= 1024 else { throw WorkflowIssue("记忆来源数量无效。", code: "chat.error.invalidMemorySourceCount") }
                for use in attempt.memoryUses ?? [] { guard use.revision > 0 else { throw WorkflowIssue("记忆来源版本无效。", code: "chat.error.invalidMemorySourceVersion") } }
                try attempt.outputFormat?.validate()
                try Self.validateNode(attempt.validationNode)
                for value in attempt.inputs.values {
                    for ref in value.datum?.assetReferences ?? [] { guard [.image, .video].contains(ref.kind) else { throw WorkflowIssue("聊天媒体端口类型无效。", code: "chat.error.invalidMediaPortType") } }
                }
            }
        }
    }
    // Defer only membership in the missing transcript. IDs, adoption, text,
    // tags and every other index-owned invariant are still checkable.
    private static func validateUnresolvedChoices(_ value: ChatContextChoices?) throws {
        guard var choices = value else { return }
        let adopted = Set(choices.adoptedRevisionIDs)
        let adoptedMessages = choices.revisions.filter { adopted.contains($0.id) }.map(\.messageID)
        guard Set(choices.revisions.map(\.id)).count == choices.revisions.count,
              choices.revisions.allSatisfy({ !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              adopted.count == choices.adoptedRevisionIDs.count,
              adoptedMessages.count == adopted.count, Set(adoptedMessages).count == adopted.count,
              Set(choices.excludedMessageIDs).count == choices.excludedMessageIDs.count,
              Set(choices.favoriteMessageIDs).count == choices.favoriteMessageIDs.count else { throw ChatLedger.corrupt }
        choices.revisions = []
        choices.adoptedRevisionIDs = []
        choices.excludedMessageIDs = []
        choices.favoriteMessageIDs = []
        try choices.validate(messages: [])
    }

    private static func validateExcerpts(_ excerpts: [ChatKnowledgeExcerpt]?) throws {
        guard let excerpts else { return }
        guard excerpts.count <= 32, Set(excerpts.map(\.id)).count == excerpts.count,
              excerpts.reduce(0, { $0 + $1.text.utf8.count }) <= 524_288 else {
            throw WorkflowIssue("资料引用数量或大小无效。", code: "chat.error.invalidKnowledgeReferences")
        }
        for excerpt in excerpts { try excerpt.validate() }
    }
    static func validateNode(_ node: WorkflowNode) throws {
        guard WorkflowModelRoutes.acceptsOrderedMessages(node.operationID),
              node.parameters["modelID"]?.string?.isEmpty == false else { throw WorkflowIssue("聊天必须使用明确的文字模型。", code: "chat.error.explicitTextModelRequired") }
        try WorkflowRegistry.standard.validate(node)
    }
    private static func validateAttachments(_ items: [ChatAttachment]) throws {
        guard items.count <= 32, Set(items.map(\.id)).count == items.count else { throw WorkflowIssue("聊天附件数量或身份无效。", code: "chat.error.invalidAttachmentIdentities") }
        for item in items {
            guard !item.name.isEmpty, item.name.utf8.count <= 512,
                  [.text, .image, .video, .document].contains(item.reference.kind),
                  item.sourceOnly != true || item.reference.kind == .text,
                  (item.textSnapshot?.utf8.count ?? 0) <= 524_288,
                  ([.text, .document].contains(item.reference.kind)) == (item.textSnapshot != nil),
                  (item.reference.kind == .document) == (item.documentSnapshot != nil) else {
                throw WorkflowIssue("聊天附件类型、快照或名称无效。", code: "chat.error.invalidAttachmentArchive")
            }
            if let document = item.documentSnapshot, let text = item.textSnapshot {
                try document.validate(reference: item.reference, text: text)
            }
        }
    }
}
