import DInference
import Foundation
import Testing
@testable import DWorkbench

@Suite("Pure chat context plan")
struct ChatContextPlanTests {
    @Test func diagnosticsUseThePackWithoutReinterpretingUserText() throws {
        let key = "workflow.validation.inputNotReadyAtAddress"
        let value = DIssue(port: "file", code: key, arguments: ["address": "a{port}"])
        #expect(value.reason == "输入尚未就绪；地址 a{port}。")
        #expect(value.errorDescription == "端口 file：输入尚未就绪；地址 a{port}。")
        let args = ["causeCode": key, "cause.address": "a{port}"]
        let outer = DIssue(code: "metadata.failure.startup", arguments: args)
        #expect(outer.reason.hasSuffix(value.reason))
        let raw = DIssue(code: "metadata.failure.startup", arguments: args, diagnosticCause: "raw {cause}")
        #expect(raw.reason.hasSuffix("raw {cause}"))
        #expect(raw.arguments == args)
        let missing = DIssue(code: "future.unknown", diagnosticCause: "raw {cause}")
        #expect(missing.reason == "future.unknown\nraw {cause}")
        #expect(try JSONDecoder().decode(DIssue.self, from: JSONEncoder().encode(raw)) == raw)
    }

    @Test func originalSeedDiagnosticSurvivesMigration() throws {
        // Already recorded diagnostics remain verbatim. A new rejection uses the current pack.
        let legacy = DIssue("旧尝试缺少可重现的冻结参数或种子，不能按当前设置冒充重现。", code: "chat.error.replayMissingParameters")
        #expect(try JSONDecoder().decode(DIssue.self, from: JSONEncoder().encode(legacy)) == legacy)
        #expect(DIssue(code: "chat.error.replayMissingParameters", diagnosticKey: "diagnostic.chat.error.replayMissingParameters") == legacy)
    }

    @Test func stableIssueArgumentsRoundTripWithoutChangingLegacyDiagnostics() throws {
        let raw = "Original diagnostic bytes"
        let issue = DIssue(raw, port: "user-port", code: "chat.error.contextBudget", arguments: ["estimatedTokens": "2049", "limit": "2048"])
        let reopened = try JSONDecoder().decode(DIssue.self, from: JSONEncoder().encode(issue))
        #expect(reopened == issue)
        #expect(reopened.reason == raw && reopened.port == "user-port")
        let legacy = try JSONDecoder().decode(DIssue.self, from: Data("{\"reason\":\"legacy\"}".utf8))
        #expect(legacy.code == nil && legacy.arguments == nil && legacy.reason == "legacy")
    }

    @Test func savedAttemptRetainsPresentationAndReplacementClearsIt() throws {
        let user = ChatMessage(parentID: nil, role: .user, text: "Keep my input")
        let reply = ChatMessage(parentID: user.id, role: .assistant, text: "", attemptID: UUID())
        var record = attempt(for: reply, user: user, status: .failed, response: nil)
        record.issue = "legacy diagnostic bytes"
        record.issueCode = "chat.error.contextBudget"
        record.issueArguments = ["estimatedTokens": "2049", "limit": "2048"]
        let encoded = try JSONEncoder().encode(record)
        let reopened = try JSONDecoder().decode(ChatAttempt.self, from: encoded)
        #expect(reopened == record && reopened.issueArguments?["limit"] == "2048")
        var legacyJSON = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacyJSON.removeValue(forKey: "issueCode"); legacyJSON.removeValue(forKey: "issueArguments")
        let legacy = try JSONDecoder().decode(ChatAttempt.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
        #expect(legacy.issue == record.issue && legacy.issueCode == nil && legacy.issueArguments == nil)
        record.issue = "different failure"
        #expect(record.issueCode == nil && record.issueArguments == nil)
        #expect(record.node == reopened.node && record.messagesJSON == reopened.messagesJSON && record.inputs == reopened.inputs)
    }

    private func attempt(for message: ChatMessage, user: ChatMessage, status: ChatAttempt.Status,
                         response: TextResponse?) -> ChatAttempt {
        var item = ChatAttempt(id: message.attemptID!, sessionID: UUID(), userMessageID: user.id,
                               assistantMessageID: message.id,
                               node: .init(operationID: WorkflowModelRoutes.qwen35, title: "chat"),
                               messagesJSON: "[]", inputs: [:], systemPrompt: "old", status: status)
        item.rawText = "raw original"
        item.response = response
        return item
    }

    @Test func explicitAdoptionAndExclusionPreserveOriginalAttempt() throws {
        let user = ChatMessage(parentID: nil, role: .user, text: "first")
        let assistant = ChatMessage(parentID: user.id, role: .assistant, text: "", attemptID: UUID())
        let source = attempt(for: assistant, user: user, status: .partial, response: nil)
        let path = [user, assistant]
        #expect(throws: (any Error).self) {
            try ChatContextPlan.build(path: path, attempts: [source], prompt: "next", attachments: [], system: "")
        }
        let plan = try ChatContextPlan.build(path: path, attempts: [source], prompt: "next", attachments: [],
                                             system: "", adopted: [assistant.id: "chosen excerpt"])
        #expect(plan.messagesJSON.contains("chosen excerpt"))
        #expect(!plan.messagesJSON.contains("raw original"))
        #expect(source.rawText == "raw original")
        #expect(source.status == .partial)
        let omitted = try ChatContextPlan.build(path: path, attempts: [source], prompt: "next", attachments: [],
                                                system: "", excluded: [user.id, assistant.id])
        #expect(!omitted.messagesJSON.contains("first"))
        #expect(source.rawText == "raw original")
        #expect(throws: (any Error).self) {
            try ChatContextPlan.build(path: path, attempts: [source], prompt: "next", attachments: [],
                                      system: "", excluded: [UUID()])
        }
        #expect(throws: (any Error).self) {
            try ChatContextPlan.build(path: path, attempts: [source], prompt: "next", attachments: [],
                                      system: "", adopted: [user.id: "illegal"])
        }
        #expect(throws: (any Error).self) {
            try ChatContextPlan.build(path: path, attempts: [source], prompt: "next", attachments: [],
                                      system: "", adopted: [assistant.id: "  "])
        }
    }

    @Test func excludingOnlyAssistantKeepsEarlierUserMessage() throws {
        let user = ChatMessage(parentID: nil, role: .user, text: "U1")
        let assistant = ChatMessage(parentID: user.id, role: .assistant, text: "", attemptID: UUID())
        let source = attempt(for: assistant, user: user, status: .completed,
                             response: .init(rawText: "A1", finalText: "A1", finishReason: .stop))
        let plan = try ChatContextPlan.build(path: [user, assistant], attempts: [source],
                                             prompt: "U2", attachments: [], system: "",
                                             excluded: [assistant.id])
        let messages = try #require(JSONSerialization.jsonObject(with: Data(plan.messagesJSON.utf8)) as? [[String: Any]])
        #expect(messages.compactMap { $0["role"] as? String } == ["user", "user"])
        #expect(plan.messagesJSON.contains("U1"))
        #expect(!plan.messagesJSON.contains("A1"))
        #expect(plan.messagesJSON.contains("U2"))
    }

    @Test func excludingOnlyUserKeepsEarlierAssistantMessage() throws {
        let user = ChatMessage(parentID: nil, role: .user, text: "U1")
        let assistant = ChatMessage(parentID: user.id, role: .assistant, text: "", attemptID: UUID())
        let source = attempt(for: assistant, user: user, status: .completed,
                             response: .init(rawText: "A1", finalText: "A1", finishReason: .stop))
        let plan = try ChatContextPlan.build(path: [user, assistant], attempts: [source],
                                             prompt: "U2", attachments: [], system: "",
                                             excluded: [user.id])
        let messages = try #require(JSONSerialization.jsonObject(with: Data(plan.messagesJSON.utf8)) as? [[String: Any]])
        #expect(messages.compactMap { $0["role"] as? String } == ["assistant", "user"])
        #expect(!plan.messagesJSON.contains("U1"))
        #expect(plan.messagesJSON.contains("A1"))
        #expect(plan.messagesJSON.contains("U2"))
        #expect(source.response?.finalText == "A1")
    }

    @Test func inspectionReportsOnlyUnambiguousRecordedCounts() throws {
        let user = ChatMessage(parentID: nil, role: .user, text: "first")
        let reply = ChatMessage(parentID: user.id, role: .assistant, text: "", attemptID: UUID())
        var saved = attempt(for: reply, user: user, status: .completed, response: nil)
        let request = InferenceRequest(model: .init(directory: URL(fileURLWithPath: "/model")),
                                       input: .text(.init(prompt: "first")))
        var record = InferenceExecutionRecord(request: request,
            backend: .init(id: "test", version: "1", capabilities: [.textGeneration]), budget: 1024)
        record.executionStarted = true
        record.measurements = ["promptTokens": "152", "generationTokens": "83"]
        saved.executionRecords = [record]
        let reopened = try JSONDecoder().decode(ChatAttempt.self, from: JSONEncoder().encode(saved))
        let section = try #require(ChatRequestInspection(attempt: reopened).sections.first { $0.id == "response" })
        #expect(section.fields.first { $0.id == "promptTokens" }?.value == "152")
        #expect(section.fields.first { $0.id == "generationTokens" }?.value == "83")
        saved.executionRecords = [record, record]
        let ambiguous = ChatRequestInspection(attempt: saved).sections.first { $0.id == "response" }
        #expect(ambiguous?.fields.contains { $0.id == "promptTokens" } == false)
    }

    @Test func budgetCountsRenderedHistoryWithoutChangingFrozenReasoning() throws {
        let user = ChatMessage(parentID: nil, role: .user, text: "first")
        let reply = ChatMessage(parentID: user.id, role: .assistant, text: "", attemptID: UUID())
        let reasoning = String(repeating: "abc\\n\\\"\\\\", count: 9_000)
        let source = attempt(for: reply, user: user, status: .completed,
                             response: .init(rawText: "raw", reasoningText: reasoning, finalText: "body", finishReason: .stop))
        func plan(_ node: WorkflowNode?, _ prompt: String = "next") throws -> ChatContextPlan {
            try ChatContextPlan.build(path: [user, reply], attempts: [source], prompt: prompt,
                                      attachments: [], system: "", configuration: node)
        }
        let legacy = try plan(nil)
        let standard = try plan(source.node)
        #expect(standard.messagesJSON == legacy.messagesJSON)
        let snapshot = try #require(JSONSerialization.jsonObject(with: Data(standard.messagesJSON.utf8)) as? [[String: Any]])
        #expect(snapshot[1]["reasoningContent"] as? String == reasoning)
        #expect(standard.messagesJSON.contains("body"))
        #expect(legacy.estimatedTokens > 8192)
        #expect(standard.estimatedTokens > 0 && standard.estimatedTokens < 128)
        let unknown = " " + standard.messagesJSON
        #expect(ChatContextPlan.estimate(unknown, node: source.node, imageCount: 0, videoCount: 0) > 8192)
        let frozen = ChatContextPlan.estimate(standard.messagesJSON, node: source.node, imageCount: 1, videoCount: 1)
        #expect(frozen == standard.estimatedTokens + 1024 + 4096)
        let other = WorkflowNode(operationID: WorkflowModelRoutes.qwen38, title: "other")
        #expect(try plan(other).estimatedTokens == legacy.estimatedTokens)
        var custom = source.node
        custom.parameters["chatTemplateOverride"] = .text("custom")
        #expect(try plan(custom).estimatedTokens == legacy.estimatedTokens)
        #expect(try plan(source.node, "<tool_response>result</tool_response>").estimatedTokens > 8192)
        #expect(try plan(source.node, reasoning).estimatedTokens > 8192)
    }

    @Test func longThinkingHistorySurvivesPlanningRegistryAndRequestValidation() throws {
        let registry = WorkflowRegistry.standard
        var node = try #require(registry.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        node.parameters["modelID"] = .text("text:fixture")
        node.parameters["task"] = .text("")
        let limit = try #require(node.parameters["maximumPromptTokens"]?.integer)
        let sessionID = UUID()
        var path = [ChatMessage](), attempts = [ChatAttempt]()
        let reasoning = String(repeating: "思", count: 1200)
        for i in 0..<300 {
            let user = ChatMessage(parentID: path.last?.id, role: .user, text: "Q\(i)")
            let reply = ChatMessage(parentID: user.id, role: .assistant, text: "", attemptID: UUID())
            let response = TextResponse(rawText: "raw", reasoningText: reasoning + "/\(i)",
                                        finalText: "A\(i)", finishReason: .stop)
            path += [user, reply]
            attempts.append(attempt(for: reply, user: user, status: .completed, response: response).rebound(to: sessionID))
        }
        let plan = try ChatContextPlan.build(path: path, attempts: attempts, prompt: "next",
                                             attachments: [], system: "", configuration: node)
        let bytes = plan.messagesJSON.utf8.count
        #expect(bytes > 1_048_576)
        #expect(plan.estimatedTokens > 0 && plan.estimatedTokens <= limit)
        node.parameters["messagesJSON"] = .text(plan.messagesJSON)
        try ChatState.validateNode(node)
        #expect(ChatContextPlan.estimate(plan.messagesJSON, node: node, imageCount: 0, videoCount: 0) == plan.estimatedTokens)
        var custom = node
        custom.parameters["chatTemplateOverride"] = .text("custom")
        #expect(ChatContextPlan.estimate(plan.messagesJSON, node: custom, imageCount: 0, videoCount: 0) == (bytes + 2) / 3)

        let messages = try #require(try WorkflowLanguageMessageForm.messages(plan.messagesJSON, images: [], videos: []))
        try #require(messages.count == 601)
        for i in 0..<300 {
            #expect(messages[2 * i] == TextMessage(role: .user, parts: [.text("Q\(i)")]))
            #expect(messages[2 * i + 1] == TextMessage(role: .assistant, parts: [.text("A\(i)")],
                                                       reasoningContent: reasoning + "/\(i)"))
        }
        #expect(messages.last == TextMessage(role: .user, parts: [.text("next")]))
        let capability = TextExecutionCapability(maximumPromptTokens: limit, maximumOutputTokens: 4096,
                                                  profile: TextExecutionCapability.qwen35VLMProfile)
        let request = TextRequest(prompt: "", execution: .init(profile: capability.profile, maximumPromptTokens: limit),
                                  messages: messages)
        #expect(try capability.resolvedPromptTokens(for: request) == limit)
        for field in ["task", "toolsJSON", "modelID"] {
            var invalid = node
            invalid.parameters[field] = .text(plan.messagesJSON)
            #expect(throws: DIssue.self) { try registry.validate(invalid) }
        }
    }

    @Test func longMessageFormsStillRejectUnknownFieldsAndOversizedToolPayloads() throws {
        let block = String(repeating: "x", count: 1_048_577)
        let registry = WorkflowRegistry.standard
        var node = try #require(registry.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        node.parameters["messagesJSON"] = .text(block)
        #expect(throws: DIssue.self) { try registry.validate(node) }
        let unknown = #"[{"role":"user","parts":[{"type":"text","text":"\#(block)","extra":true}]}]"#
        let call = #"[{"role":"assistant","parts":[],"toolCalls":[{"id":"a","name":"lookup","arguments":{"q":"\#(block)"}}]}]"#
        let result = #"[{"role":"tool","toolCallID":"a","parts":[{"type":"text","text":"\#(block)"}]}]"#
        for json in [unknown, call, result] {
            #expect(throws: DIssue.self) {
                try WorkflowLanguageMessageForm.messages(json, images: [], videos: [])
            }
        }
        let tools = #"[{"name":"lookup","description":"\#(block)","parameters":{"type":"object"}}]"#
        #expect(throws: DIssue.self) { try WorkflowLanguageMessageForm.tools(tools) }
    }

    @Test func toolStateCannotBeAdoptedAndCompletedReasoningIsReal() throws {
        let user = ChatMessage(parentID: nil, role: .user, text: "first")
        let assistant = ChatMessage(parentID: user.id, role: .assistant, text: "", attemptID: UUID())
        let tool = TextToolCall(id: "call", name: "lookup", arguments: [:])
        let unsafe = attempt(for: assistant, user: user, status: .partial,
                             response: .init(rawText: "partial", finalText: "partial", toolCalls: [tool], finishReason: .toolCalls))
        #expect(throws: (any Error).self) {
            try ChatContextPlan.build(path: [user, assistant], attempts: [unsafe], prompt: "next", attachments: [],
                                      system: "", adopted: [assistant.id: "approved"])
        }
        let finished = attempt(for: assistant, user: user, status: .completed,
                               response: .init(rawText: "raw", reasoningText: "real reasoning", finalText: "final", finishReason: .stop))
        let original = try ChatContextPlan.build(path: [user, assistant], attempts: [finished],
                                                 prompt: "next", attachments: [], system: "")
        #expect(original.messagesJSON.contains("real reasoning"))
        #expect(original.messagesJSON.contains("final"))
        let revised = try ChatContextPlan.build(path: [user, assistant], attempts: [finished],
                                                prompt: "next", attachments: [], system: "",
                                                adopted: [assistant.id: "editor text"])
        #expect(revised.messagesJSON.contains("editor text"))
        #expect(!revised.messagesJSON.contains("real reasoning"))
        #expect(finished.response?.finalText == "final")
    }

    @Test func emptyTerminalAttemptsAllowContinuationWithoutChangingHistory() throws {
        let user = ChatMessage(parentID: nil, role: .user, text: "original question")
        let answer = ChatMessage(parentID: user.id, role: .assistant, text: "", attemptID: UUID())
        let partial = attempt(for: answer, user: user, status: .partial, response: nil)
        let next = ChatMessage(parentID: answer.id, role: .user, text: "cancelled question")
        let empty = ChatMessage(parentID: next.id, role: .assistant, text: "", attemptID: UUID())
        for status in [ChatAttempt.Status.cancelled, .failed] {
            var terminal = attempt(for: empty, user: next, status: status, response: nil)
            terminal.rawText = ""
            terminal.issue = "retained failure"
            let original = terminal
            let plan = try ChatContextPlan.build(path: [user, answer, next, empty], attempts: [partial, terminal],
                prompt: "try again", attachments: [], system: "", adopted: [answer.id: "chosen partial"])
            let messages = try #require(JSONSerialization.jsonObject(with: Data(plan.messagesJSON.utf8)) as? [[String: Any]])
            #expect(messages.compactMap { $0["role"] as? String } == ["user", "assistant", "user", "user"])
            #expect(plan.messagesJSON.contains("chosen partial") && plan.messagesJSON.contains("cancelled question"))
            #expect(!plan.messagesJSON.contains("raw original"))
            #expect(terminal == original && partial.rawText == "raw original")
            let revised = try ChatContextPlan.build(path: [next, empty], attempts: [terminal], prompt: "next",
                attachments: [], system: "", adopted: [empty.id: "explicit replacement"])
            #expect(revised.messagesJSON.contains("explicit replacement"))
        }
    }

    @Test func explicitlyStoppedRoundUsesOnlySeparatedBody() throws {
        let user = ChatMessage(parentID: nil, role: .user, text: "first")
        let answer = ChatMessage(parentID: user.id, role: .assistant, text: "", attemptID: UUID())
        for body in ["retained", ""] {
            var item = attempt(for: answer, user: user, status: .partial, response:
                TextResponse(rawText: "private" + body, reasoningText: "private", finalText: body, finishReason: .incomplete))
            item.languageEnd = .init(.stopped)
            #expect(item.stoppedBeforeAnswer == body.isEmpty)
            func plan(_ attempt: ChatAttempt, adopted: [UUID: String] = [:]) throws -> String {
                try ChatContextPlan.build(path: [user, answer], attempts: [attempt], prompt: "next",
                                          attachments: [], system: "", adopted: adopted).messagesJSON
            }
            let context = try plan(item)
            #expect(context.contains("next") && !context.contains("private") && !context.contains("raw original"))
            #expect(context.contains("assistant") == !body.isEmpty)
            #expect(answer.textForUse(attempt: item, selectedAnswer: nil) == body)
            if !body.isEmpty {
                #expect(context.contains(body))
                #expect(try plan(item, adopted: [answer.id: "edited"]).contains("edited"))
            }
            for cause in [WorkflowLanguageEnd.Cause.executionError, .length, .cleanupUnconfirmed] {
                item.languageEnd = .init(cause)
                #expect(throws: (any Error).self) { try plan(item) }
            }
        }
    }

    @Test func emptyTerminalExceptionDoesNotDiscardContentOrNonterminalState() throws {
        let user = ChatMessage(parentID: nil, role: .user, text: "question")
        let answer = ChatMessage(parentID: user.id, role: .assistant, text: "", attemptID: UUID())
        var base = attempt(for: answer, user: user, status: .cancelled, response: nil)
        base.rawText = ""
        var cases: [ChatAttempt] = []
        for text in ["partial", " "] { var item = base; item.rawText = text; cases.append(item) }
        for status in [ChatAttempt.Status.partial, .interrupted, .completed, .running, .saving] {
            var item = base; item.status = status; cases.append(item)
        }
        for response in [TextResponse(rawText: "", finalText: "", finishReason: .stop),
                         TextResponse(rawText: "", reasoningText: "reasoning", finalText: "", finishReason: .incomplete),
                         TextResponse(rawText: "", reasoningText: "reasoning", finalText: "", finishReason: .stop),
                         TextResponse(rawText: "", finalText: "", toolCalls: [.init(id: "call", name: "lookup", arguments: [:])], finishReason: .toolCalls)] {
            var item = base; item.response = response; cases.append(item)
        }
        let output = WorkflowAssetReference(projectID: UUID(), assetID: UUID(), kind: .text,
                                            sha256: String(repeating: "a", count: 64))
        var published = base; published.output = output; cases.append(published)
        let withAttachment = ChatMessage(id: answer.id, parentID: user.id, role: .assistant, text: "",
            attachments: [.init(name: "output", reference: output, textSnapshot: "source")], attemptID: answer.attemptID)
        #expect(throws: (any Error).self) {
            try ChatContextPlan.build(path: [user, withAttachment], attempts: [base], prompt: "next", attachments: [], system: "")
        }
        for item in cases {
            #expect(throws: (any Error).self) {
                try ChatContextPlan.build(path: [user, answer], attempts: [item], prompt: "next", attachments: [], system: "")
            }
        }
        let withText = ChatMessage(id: answer.id, parentID: user.id, role: .assistant, text: "retained text", attemptID: answer.attemptID)
        #expect(throws: (any Error).self) {
            try ChatContextPlan.build(path: [user, withText], attempts: [base], prompt: "next", attachments: [], system: "")
        }
    }

    @Test func mixedAttachmentsKeepOrderAndEmptySystemAddsNothing() throws {
        let project = UUID()
        func attachment(_ kind: WorkflowDataKind, _ name: String, _ text: String? = nil) -> ChatAttachment {
            .init(name: name, reference: .init(projectID: project, assetID: UUID(), kind: kind,
                                               sha256: String(repeating: "a", count: 64)), textSnapshot: text)
        }
        let media = [attachment(.image, "one"), attachment(.text, "notes", "source"),
                     attachment(.video, "clip"), attachment(.image, "two")]
        let plan = try ChatContextPlan.build(path: [], attempts: [], prompt: "question", attachments: media, system: "")
        #expect(plan.images == [media[0].reference, media[3].reference])
        #expect(plan.videos == [media[2].reference])
        let objects = try #require(JSONSerialization.jsonObject(with: Data(plan.messagesJSON.utf8)) as? [[String: Any]])
        #expect(objects.count == 1)
        let parts = try #require(objects[0]["parts"] as? [[String: Any]])
        #expect(parts.compactMap { $0["type"] as? String } == ["image", "text", "video", "image", "text"])
        #expect(plan.estimatedTokens == (plan.messagesJSON.utf8.count + 2) / 3 + 2 * 1024 + 4096)
    }
}
