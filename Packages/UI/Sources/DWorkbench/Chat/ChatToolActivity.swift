import Foundation

/// Explicit operations only; model prose never invokes these tools.
public enum ChatToolRequest: Codable, Sendable, Equatable {
    case generate(ChatMediaGeneration)
    case calculator(ChatDeterministicTools.ArithmeticRequest)
    case units(ChatDeterministicTools.UnitRequest)
    case time(ChatDeterministicTools.TimeRequest)
    case csv(WorkflowAssetReference, columns: [String])
    case python(code: String, inputs: [WorkflowAssetReference])
    case webSearch(query: String, language: ChatWebLanguage)
    case webRead(ChatWebSearchHit)
    case providerSearch(query: String, provider: ChatSearchProvider)
    case pageRead(URL)
    case mcp(endpoint: String, tool: String, argumentsJSON: String)

    public var identifier: String {
        switch self {
        case .generate: "d.chat.generate.v1"
        case .calculator: "d.chat.calculate.v1"
        case .units: "d.chat.units.v1"
        case .time: "d.chat.time.v1"
        case .csv: "d.chat.csv.v1"
        case .python: "d.chat.python.wasi.v1"
        case .webSearch: "d.chat.wikipedia.search.v1"
        case .webRead: "d.chat.wikipedia.read.v1"
        case .providerSearch: "d.chat.search.v1"
        case .pageRead: "d.chat.webpage.read.v1"
        case .mcp: "d.chat.mcp.call.v1"
        }
    }
    public var usesNetwork: Bool {
        switch self { case .webSearch, .webRead, .providerSearch, .pageRead: true; default: false }
    }
    /// API search metadata is transient; only the request and completion receipt persist.
    public var hasTransientResult: Bool {
        if case .providerSearch = self { true } else { false }
    }
    public var parents: [WorkflowAssetReference] {
        switch self {
        case .generate(let generation): generation.references
        case .csv(let reference, _): [reference]
        case .python(_, let inputs): inputs
        default: []
        }
    }
}

public struct ChatToolActivity: Codable, Sendable, Equatable, Identifiable {
    public enum Status: String, Codable, Sendable { case running, completed, failed, cancelled, interrupted }
    public let id: UUID
    public let request: ChatToolRequest
    public let startedAt: Date
    public var endedAt: Date?
    public var status: Status
    /// Persisted before publication, so a save retry never repeats a network/tool call.
    public var resultJSON: String?
    public var output: WorkflowAssetReference?
    public var issue: String? { didSet { issueCode = nil; issueArguments = nil } }
    public var issueCode: String?
    public var issueArguments: [String: String]?
    /// nil for older receipts or when no reliable sent-request evidence exists.
    public var remoteOutcomeUnconfirmed: Bool?
    public var remoteRequestSent: Bool?
    public init(id: UUID = UUID(), request: ChatToolRequest) {
        self.id = id; self.request = request; startedAt = Date(); status = .running
    }
    public func validate() throws {
        if case .python(let code, let inputs) = request {
            guard !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  code.utf8.count <= 65_536, !code.contains("\0"), inputs.count <= 8,
                  Set(inputs).count == inputs.count, inputs.allSatisfy({ $0.kind == .text }) else {
                throw DIssue(code: "chat.error.pythonSelectionRequired")
            }
        }
        if case .mcp(let endpoint, let tool, let arguments) = request {
            _ = try ChatMCPService.validateEndpoint(endpoint)
            guard !tool.isEmpty, tool.utf8.count <= 1024 else { throw ChatMCPError.unknownTool }
            _ = try ChatMCPService.parseArguments(arguments)
        }
        if case .generate(let media) = request {
            try media.validate()
            if let output {
                guard output.kind == media.kind, ChatMediaGeneration.validDigest(output.sha256),
                      media.references.allSatisfy({ $0.projectID == output.projectID && $0.assetID != output.assetID })
                else { throw DIssue(code: "chat.error.invalidToolRecord") }
            }
            guard resultJSON == nil,
                  status != .completed || output != nil else { throw DIssue(code: "chat.error.invalidToolRecord") }
        } else {
            guard output == nil || output?.kind == .text,
                  status != .completed || resultJSON != nil || request.hasTransientResult,
                  !request.hasTransientResult || (resultJSON == nil && output == nil) else {
                throw DIssue(code: "chat.error.invalidToolRecord")
            }
        }
        let requestBytes = try JSONEncoder().encode(request)
        guard requestBytes.count <= 65_536, (resultJSON?.utf8.count ?? 0) <= 2_097_152,
              (issue?.utf8.count ?? 0) <= 16_384, (issueCode?.utf8.count ?? 0) <= 256 else { throw DIssue(code: "chat.error.invalidToolRecord") }
    }
}

public struct ChatWebOptions: Codable, Sendable, Equatable {
    public var allowed = false
    public var automaticSearch = false
    public var language: ChatWebLanguage = .zh
    /// nil in legacy documents requires an explicit new provider choice. It is not a fallback.
    public var provider: ChatSearchProvider?
    public init() {}
}

/// Tool records may advance while the sending input must stay fixed across every await.
struct ChatAutomaticWebInput {
    private let captured: ChatSession
    init(_ session: ChatSession) { captured = session }
    func validate(_ current: ChatSession, addedAttachment: ChatAttachment? = nil) throws {
        var comparable = current
        comparable.toolActivities = captured.toolActivities
        if let addedAttachment, !captured.attachments.contains(where: { $0.reference == addedAttachment.reference }) {
            guard comparable.attachments.filter({ $0.reference == addedAttachment.reference }) == [addedAttachment] else {
                throw DIssue("The adopted web source changed or was removed; no model request was sent.", code: "chat.error.adoptedWebSourceChanged")
            }
            comparable.attachments.removeAll { $0.reference == addedAttachment.reference }
        }
        guard comparable == captured else {
            throw DIssue("The conversation changed while preparing web sources. Results remain saved; no model request was sent.", code: "chat.error.webSourceConversationChanged")
        }
    }
}
