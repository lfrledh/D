import Foundation

extension ChatToolRequest {
    func execute(store: ProjectStore, authorized: Bool, web: ChatWebSearchClient, mcp: (any ChatMCPServing)?,
                 search: ChatSearchClient = .init(), credential: String? = nil,
                 page: ChatWebPageClient = .init(), python: ChatPythonClient = .init()) async throws -> String {
        @Sendable func encoded<T: Encodable>(_ value: T) throws -> String {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            let data = try encoder.encode(value)
            guard data.count <= 2_097_152 else { throw DIssue(code: "chat.error.toolResultStorageBudget") }
            return String(decoding: data, as: UTF8.self)
        }
        switch self {
        case .generate:
            // Tool JSON and remote-tool permissions never authorize inference.
            throw DIssue(code: "chat.error.invalidToolRecord")
        case .calculator(let request): return try await WorkflowCPU.run { try encoded(ChatDeterministicTools.calculate(request)) }
        case .units(let request): return try await WorkflowCPU.run { try encoded(ChatDeterministicTools.convert(request)) }
        case .time(let request): return try await WorkflowCPU.run { try encoded(ChatDeterministicTools.convert(request)) }
        case .csv(let reference, let columns):
            guard reference.kind == .text else { throw DIssue(code: "chat.error.csvTextRequired") }
            let bytes = try await store.workflowData(reference)
            return try await WorkflowCPU.run { try encoded(ChatDeterministicTools.analyze(.init(csvData: bytes, numericColumns: columns))) }
        case .python(let code, let references):
            var inputs: [ChatPythonInput] = []
            for (index, reference) in references.enumerated() {
                guard reference.kind == .text else { throw DIssue(code: "chat.error.pythonTextRequired") }
                try Task.checkCancellation()
                let bytes = try await store.workflowData(reference)
                inputs.append(.init(name: "input-\(index + 1).csv", data: bytes))
            }
            return try encoded(await python.run(code: code, inputs: inputs))
        case .webSearch(let query, let language): return try encoded(await web.search(query, language: language, networkAuthorized: authorized))
        case .webRead(let hit): return try encoded(await web.readPage(hit, networkAuthorized: authorized))
        case .providerSearch(let query, let provider):
            guard let credential else { throw ChatSearchError.invalidCredential }
            return try encoded(await search.searchResponse(query: query, provider: provider, credential: credential, networkAuthorized: authorized))
        case .pageRead(let url): return try encoded(await page.read(url, networkAuthorized: authorized))
        case .mcp(let endpoint, let tool, let arguments):
            guard let mcp, await mcp.status() == .connected(endpoint: endpoint) else { throw ChatMCPError.notConnected }
            return try await mcp.callTool(name: tool, argumentsJSON: arguments, permitted: authorized, timeoutSeconds: 30).resultJSON
        }
    }
}
