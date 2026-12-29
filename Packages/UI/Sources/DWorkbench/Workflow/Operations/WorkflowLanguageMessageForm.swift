import DInference
import Foundation

/// Shared Quick/Canvas form transport. Media are indexes into admitted asset
/// ports, never arbitrary paths or URLs supplied by a text field.
enum WorkflowLanguageMessageForm {
    static let optionalFields: Set<String> = ["messagesJSON", "toolsJSON", "thinking", "reasoningEffort", "preserveThinking", "seed", "memoryBudgetGiB", "loadingStrategy", "chatTemplateOverride", "thinkingBudgetTokens", "topK", "minP", "presencePenalty", "repetitionPenalty"]
    static let fields: [WorkflowFieldDefinition] = [
        .init("memoryBudgetGiB", "显式内存预算 GiB（0使用运行时策略）", .integer, .integer(0)),
        .init("loadingStrategy", "加载方式（精度不变）", .choice(["automatic", "resident", "ssdLayered"]), .text("automatic")),
        .init("messagesJSON", "有序消息 JSON（留空使用任务；媒体 index 从0开始）", .text(multiline: true), .text("")),
        .init("toolsJSON", "工具声明 JSON（仅声明，不自动执行）", .text(multiline: true), .text("")),
        .init("thinking", "思考", .choice(["model", "on", "off"]), .text("model")),
        .init("reasoningEffort", "思考强度（27B）", .choice(["model", "low", "medium", "xhigh"]), .text("model")),
        .init("preserveThinking", "保留历史思考（27B）", .choice(["model", "on", "off"]), .text("model")),
        .init("seed", "文字随机种子（留空随机）", .text(multiline: false), .text("")),
    ]
    static let loadingFields = fields.filter { ["memoryBudgetGiB", "loadingStrategy"].contains($0.id) }
    static let planningFields = loadingFields + [
        WorkflowFieldDefinition("thinking", "思考", .choice(["model", "on", "off"]), .text("off"))
    ]

    static func requestedThinking(_ parameters: [String: WorkflowScalar], operation: String,
                                  identity: String) throws -> TextThinkingOptions? {
        let choice = try thinking(parameters)
        guard operation == "d.model.language", !WorkflowModelRoutes.exposesThinking(identity) else { return choice }
        // A disabled switch on a text-only planner does not add an unsupported
        // template option. Never silently drop a request to enable reasoning.
        if choice != nil, parameters["thinking"]?.string != "off" {
            throw DIssue(code: "workflow.issue.unknownThinkingSetting")
        }
        return nil
    }

    static func loadingFields(layered: Bool) -> [WorkflowFieldDefinition] {
        guard !layered else { return loadingFields }
        return loadingFields.map { field in
            guard field.id == "loadingStrategy" else { return field }
            return .init(field.id, field.title, .choice(["automatic", "resident"]), field.defaultValue)
        }
    }

    static func loadingStrategy(_ parameters: [String: WorkflowScalar]) throws -> TextLoadingStrategy? {
        guard let value = parameters["loadingStrategy"] else { return nil }
        if value == .text("automatic") { return .resident }
        guard case .text(let raw) = value, let strategy = TextLoadingStrategy(rawValue: raw) else {
            throw DIssue(code: "workflow.issue.textLoadingInvalid")
        }
        return strategy
    }
    static func memoryBudgetBytes(_ parameters: [String: WorkflowScalar]) throws -> UInt64? {
        guard let value = parameters["memoryBudgetGiB"] else { return nil }
        guard case .integer(let budget) = value, budget >= 0,
              let gib = UInt64(exactly: budget), gib <= UInt64(Int64.max) / 1_073_741_824 else {
            throw DIssue(code: "workflow.issue.memoryBudgetRange")
        }
        return gib == 0 ? nil : gib * 1_073_741_824
    }
    private struct Message: Decodable {
        let role: TextMessageRole
        let parts: [Part]
        let reasoningContent: String?
        let toolCalls: [TextToolCall]?
        let toolCallID: String?
    }
    private struct Part: Decodable { let type: String; let text: String?; let index: Int? }
    static func messages(_ json: String, images: [TextImageReference], videos: [TextVideoReference]) throws -> [TextMessage]? {
        guard !json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let forms = try decodeForms(json)
        var usedImages = Set<Int>(), usedVideos = Set<Int>()
        let messages = try forms.map { message in
            let parts = try message.parts.map { part -> TextMessagePart in
                switch part.type {
                case "text":
                    guard let text = part.text, part.index == nil else { throw DIssue(code: "workflow.issue.textPartMediaIndex") }
                    return .text(text)
                case "image":
                    guard part.text == nil, let i = part.index, images.indices.contains(i) else { throw DIssue(code: "workflow.issue.imagePartIndex") }
                    usedImages.insert(i); return .image(images[i])
                case "video":
                    guard part.text == nil, let i = part.index, videos.indices.contains(i) else { throw DIssue(code: "workflow.issue.videoPartIndex") }
                    usedVideos.insert(i); return .video(videos[i])
                default: throw DIssue(code: "workflow.issue.messagePartType")
                }
            }
            return TextMessage(role: message.role, parts: parts, reasoningContent: message.reasoningContent,
                toolCalls: message.toolCalls, toolCallID: message.toolCallID)
        }
        guard usedImages == Set(images.indices), usedVideos == Set(videos.indices) else {
            throw DIssue(code: "workflow.issue.messageUnusedMedia")
        }
        return messages
    }
    private static func decodeForms(_ json: String) throws -> [Message] {
        let data = Data(json.utf8)
        var remainingToolBytes = toolByteBudget
        for object in try objects(data) {
            try keys(object, allowed: ["role", "parts", "reasoningContent", "toolCalls", "toolCallID"])
            if let parts = object["parts"] as? [[String: Any]] {
                for part in parts { try keys(part, allowed: ["type", "text", "index"]) }
            }
            if let calls = object["toolCalls"] as? [[String: Any]] {
                for call in calls { try keys(call, allowed: ["id", "name", "arguments", "validationError"]) }
            }
            // Bound embedded tool JSON before decoding recursive TextJSONValue arguments.
            // Ordinary turns and assistant reasoning are not tool payloads.
            if data.count > toolByteBudget {
                if object["role"] as? String == "tool" {
                    remainingToolBytes -= try JSONSerialization.data(withJSONObject: object).count
                } else if let calls = object["toolCalls"] as? [Any] {
                    remainingToolBytes -= try JSONSerialization.data(withJSONObject: calls).count
                }
                try checkToolBudget(remainingToolBytes)
            }
        }
        return try JSONDecoder().decode([Message].self, from: data)
    }

    // An archived turn may mention the same attachment index more than once.
    // Charge each occurrence before reserving the draft or adding any attempts.
    static func imageUses(_ json: String, count: Int) throws -> Int {
        var total = 0, used = Set<Int>()
        for message in try decodeForms(json) {
            for part in message.parts where part.type == "image" {
                guard part.text == nil, let i = part.index, (0..<count).contains(i) else {
                    throw DIssue(code: "workflow.issue.imagePartIndex")
                }
                used.insert(i)
                total += 1
            }
        }
        guard used.count == count else { throw DIssue(code: "workflow.issue.messageUnusedMedia") }
        return total
    }

    static func tools(_ json: String) throws -> [TextToolDefinition]? {
        try checkToolBudget(toolByteBudget - json.utf8.count)
        guard !json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let data = Data(json.utf8)
        for object in try objects(data) { try keys(object, allowed: ["name", "description", "parameters"]) }
        return try JSONDecoder().decode([TextToolDefinition].self, from: data)
    }
    static func thinking(_ p: [String: WorkflowScalar]) throws -> TextThinkingOptions? {
        func flag(_ key: String) throws -> Bool? {
            switch p[key]?.string ?? "model" { case "model": nil; case "on": true; case "off": false
            default: throw DIssue(code: "workflow.issue.unknownThinkingSetting") }
        }
        let enabled = try flag("thinking"), preserve = try flag("preserveThinking")
        let value = p["reasoningEffort"]?.string ?? "model"
        let effort: TextReasoningEffort?
        if value == "model" { effort = nil }
        else { guard let parsed = TextReasoningEffort(rawValue: value) else { throw DIssue(code: "workflow.issue.unknownThinkingEffort") }; effort = parsed }
        let budget = p["thinkingBudgetTokens"]?.integer
        guard enabled != nil || preserve != nil || effort != nil || budget != nil else { return nil }
        return .init(enableThinking: enabled, reasoningEffort: effort, preserveThinking: preserve, thinkingBudgetTokens: budget)
    }
    static func seed(_ p: [String: WorkflowScalar]) throws -> UInt64? {
        let text = p["seed"]?.string ?? ""
        if text.isEmpty { return nil }
        guard let value = UInt64(text), String(value) == text else { throw DIssue(code: "workflow.issue.seedUInt64Required") }
        return value
    }
    private static let toolByteBudget = 1_048_576
    private static func checkToolBudget(_ remaining: Int) throws {
        guard remaining >= 0 else { throw DIssue(code: "workflow.issue.messageToolsParsingBudget") }
    }
    private static func objects(_ data: Data) throws -> [[String: Any]] {
        guard let objects = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw DIssue(code: "workflow.issue.messageToolsArrayRequired")
        }
        return objects
    }
    private static func keys(_ object: [String: Any], allowed: Set<String>) throws {
        let unknown = Set(object.keys).subtracting(allowed)
        guard unknown.isEmpty else { throw DIssue(code: "workflow.validation.messageToolFieldsUnsupported", arguments: ["fields": String(describing: unknown.sorted().joined(separator: ", "))]) }
    }
}
