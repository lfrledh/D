import DInference
import CryptoKit
import Foundation
import Observation

extension ChatController {
    /// Check the frozen conversation before taking ownership of the draft.
    /// Count uses, not distinct files. The engine checks the message parts again.
    static func validateDeclaredMedia(_ inputs: [String: WorkflowValue], node: WorkflowNode) throws {
        guard let route = DeclaredModel.route(node.operationID), route.ordered else { return }
        if inputs["video"] != nil || inputs["videos"] != nil {
            throw DIssue(nodeID: node.id, port: "video", code: "workflow.issue.videoInputUnsupported")
        }
        if let value = inputs["images"] {
            guard let spec = route.schema.inputs["images"],
                  let port = route.inputs.first(where: { $0.id == "images" }) else {
                throw DIssue(nodeID: node.id, port: "images", code: "workflow.issue.imageInputUnsupported")
            }
            let refs = try port.resolveAssets(value)
            let uses = try WorkflowLanguageMessageForm.imageUses(node.parameters["messagesJSON"]?.string ?? "", count: refs.count)
            guard uses <= (spec.maximum ?? 1) else {
                throw DIssue(nodeID: node.id, port: "images", code: "media.sources.limit")
            }
        }
        try WorkflowRegistry.standard.validateInputs(inputs, node: node, connectedPorts: Set(inputs.keys))
    }

    func prepared(_ path: [ChatMessage], session: ChatSession, prompt: String, attachments: [ChatAttachment],
                          node source: WorkflowNode, excerpts: [ChatKnowledgeExcerpt], automaticSearch: ChatAutomaticSearch? = nil) async throws -> (WorkflowNode, String, [String: WorkflowValue], [ChatMemoryUse], [ChatContextSummary]) {
        let plan = try contextPlan(session, path: path, prompt: prompt, attachments: attachments, excerpts: excerpts, automaticSearch: automaticSearch, configuration: source)
        let excluded = Set(session.contextChoices?.excludedMessageIDs ?? [])
        for item in path.filter({ !excluded.contains($0.id) }).flatMap(\.attachments) + attachments {
            _ = try await store.workflowData(item.reference)
        }
        for reference in Set(path.filter { !excluded.contains($0.id) }
            .flatMap { $0.knowledgeExcerpts ?? [] }.map(\.source)) {
            _ = try await store.workflowData(reference)
        }
        for excerpt in excerpts {
            guard state.knowledgeDocuments?.contains(where: { $0.material.reference == excerpt.source }) == true else {
                throw DIssue(code: "chat.error.quoteSourceChanged")
            }
            _ = try await store.workflowData(excerpt.source)
        }
        let limit = source.parameters["maximumPromptTokens"]?.integer ?? 0
        // An estimate can overcount a template, a repetitive text or media.
        // The selected token limit is frozen into execution and enforced by
        // the backend on the actual rendered input, including comparisons.
        guard limit > 0 else { throw DIssue(code: "chat.error.contextBudget", arguments: ["estimatedTokens": String(plan.estimatedTokens), "limit": String(limit)]) }
        var node = source
        if WorkflowModelRoutes.canChooseSeed(node.operationID),
           (node.parameters["seed"]?.string ?? "").isEmpty {
            node.parameters["seed"] = .text(String(UInt64.random(in: .min ... .max)))
        }
        node.parameters["task"] = .text("")
        node.parameters["messagesJSON"] = .text(plan.messagesJSON)
        try WorkflowRegistry.standard.validate(node)
        func port(_ refs: [WorkflowAssetReference], kind: WorkflowDataKind) -> WorkflowValue? {
            guard !refs.isEmpty else { return nil }
            return .data(.list(element: .asset(kind), items: refs.map { .init(id: UUID().uuidString, value: .asset($0)) }))
        }
        var inputs: [String: WorkflowValue] = [:]
        if let value = port(plan.images, kind: .image) { inputs["images"] = value }
        if let value = port(plan.videos, kind: .video) { inputs["video"] = value }
        return (node, plan.messagesJSON, inputs, plan.memoryUses, plan.summaryUses)
    }

    /// The preview uses the exact same immutable request and source checks as send.
    public func previewTemplate(sessionID: UUID) async throws -> TextTemplatePreview {
        try requireLoaded()
        guard allowsSubmission(), !isRunning, pendingSaveAttemptID == nil else { throw DIssue(code: "chat.error.templatePreviewBusy") }
        let captured = state.sessions[try index(sessionID)]
        guard let node = captured.configuration, !captured.archived, captured.contextChoices?.deletedAt == nil else {
            throw DIssue(code: "chat.error.chooseSessionModel")
        }
        var path = try captured.path(to: captured.selectedLeafID)
        var prompt = captured.draft, attachments = captured.attachments, excerpts = captured.knowledgeExcerpts ?? []
        if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let user = path.last, user.role == .user {
            path = try captured.path(to: user.parentID)
            prompt = user.text; attachments = user.attachments; excerpts = user.knowledgeExcerpts ?? []
        }
        let prepared = try await prepared(path, session: captured, prompt: prompt,
            attachments: attachments, node: node, excerpts: excerpts)
        let (preview, _, checked) = try await addingMediaTools(to: prepared.0, sessionID: sessionID, inputs: prepared.2, submitted: nil)
        guard allowsSubmission(), !isRunning, state.sessions[try index(sessionID)] == captured else {
            throw DIssue(code: "chat.error.previewChanged")
        }
        try Self.validateDeclaredMedia(prepared.2, node: preview)
        if let checked { return checked }
        let service = try makeServices()
        let result = try await service.previewLanguageTemplate(node: preview, inputs: prepared.2)
        try Task.checkCancellation()
        guard allowsSubmission(), state.sessions[try index(sessionID)] == captured else {
            throw DIssue(code: "chat.error.previewChanged")
        }
        return result
    }

    /// The SDK receives only a verified local original. No cloud fallback or automatic send.
    public func transcribeSpeech(_ reference: WorkflowAssetReference, sessionID: UUID,
                                 locale: String, transcriptName: String = "Speech transcription", draftName: String = "Transcription draft") async throws {
        try requireLoaded(); let captured = state.sessions[try index(sessionID)]
        guard allowsSubmission(), !isRunning, !isTranscribing, !captured.archived,
              captured.contextChoices?.deletedAt == nil, reference.kind == .audio else { throw DIssue(code: "chat.error.transcriptionUnavailable") }
        isTranscribing = true
        let service = speech
        let task = Task { @MainActor [self] in
            let (url, _) = try await store.workflowMedia(reference)
            _ = try await store.workflowData(reference)
            try Task.checkCancellation()
            let result = try await service.transcribeFile(at: url, localeIdentifier: locale)
            try Task.checkCancellation()
            let i = try index(sessionID)
            guard allowsSubmission(), !state.sessions[i].archived, state.sessions[i].contextChoices?.deletedAt == nil else {
                throw DIssue(code: "chat.error.transcriptionSessionClosed")
            }
            let asset = try await store.publishWorkflowAsset(data: Data(result.text.utf8), mediaType: "text/plain",
                name: transcriptName, parents: [reference], operationID: "d.chat.local-transcription",
                details: ["recognition.route": result.route, "recognition.locale": result.localeIdentifier])
            try Task.checkCancellation()
            let current = try index(sessionID)
            guard allowsSubmission(), !state.sessions[current].archived, state.sessions[current].contextChoices?.deletedAt == nil else {
                throw DIssue(code: "chat.error.transcriptionAssetsRetained")
            }
            state.sessions[current].pendingSpeechDraft = .init(name: draftName, reference: asset.record.reference,
                textSnapshot: result.text, sourceOnly: true)
            changed(); try await flush()
        }
        speechTask = task
        defer { speechTask = nil; isTranscribing = false }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    public func cancelSpeechTranscription() async {
        speechTask?.cancel(); speechService?.cancelTranscription()
        _ = try? await speechTask?.value
    }
    public func adoptSpeechDraft(sessionID: UUID) throws {
        try requireLoaded(); let i = try index(sessionID)
        guard let original = speechDrafts[sessionID], let text = original.textSnapshot,
              !state.sessions[i].archived, state.sessions[i].contextChoices?.deletedAt == nil else { throw DIssue(code: "chat.error.noTranscriptionToAdopt") }
        let updated = state.sessions[i].draft + (state.sessions[i].draft.isEmpty ? "" : "\n") + text
        guard state.sessions[i].attachments.count < 32 else { throw DIssue(code: "chat.error.transcriptionDraftLimit") }
        state.sessions[i].draft = updated
        state.sessions[i].attachments.append(original)
        state.sessions[i].pendingSpeechDraft = nil; changed()
    }
    public func discardSpeechDraft(sessionID: UUID) throws {
        try requireLoaded(); state.sessions[try index(sessionID)].pendingSpeechDraft = nil; changed()
    }

    /// An explicit endpoint grant is independent of the Wikipedia switch. No auto-connect on load.
    public func connectMCP(endpoint: String, sessionID: UUID, permitted: Bool) async throws {
        try requireLoaded(); let i = try index(sessionID)
        guard permitted else { throw ChatMCPError.permissionDenied }
        _ = try ChatMCPService.validateEndpoint(endpoint)
        guard allowsSubmission(), !isToolRunning, !isMCPConnecting, !isMCPStopping, mcpSessionID == nil,
              !state.sessions[i].archived, state.sessions[i].contextChoices?.deletedAt == nil else { throw ChatMCPError.busy }
        state.sessions[i].mcpEndpoint = endpoint; changed()
        mcpSessionID = sessionID; mcpStatus = .connecting
        let task = Task { @MainActor [self] in
            defer { mcpConnectionTask = nil }
            do {
                try await flush(); try Task.checkCancellation()
                try await mcpService.connect(endpoint: endpoint, permitted: true, timeoutSeconds: 30)
                let tools = try await mcpService.listTools(timeoutSeconds: 30); try Task.checkCancellation()
                let si = try index(sessionID)
                guard allowsSubmission(), !state.sessions[si].archived, state.sessions[si].contextChoices?.deletedAt == nil else { throw CancellationError() }
                mcpTools = tools; mcpStatus = .connected(endpoint: endpoint)
            } catch {
                // A concurrent disconnect owns the drain and final connection state.
                if mcpDisconnectTask == nil {
                    await mcpService.disconnect(); mcpStatus = await mcpService.status()
                    mcpSessionID = nil; mcpTools = []
                }
                throw error
            }
        }
        mcpConnectionTask = task
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    public func disconnectMCP() async {
        if let task = mcpDisconnectTask { await task.value; return }
        // Capture owners before suspension. A web/CSV task in the same conversation is unrelated.
        let connection = mcpConnectionTask
        let call = activeToolIsMCP ? toolTask : nil
        connection?.cancel(); call?.cancel()
        isMCPStopping = true; mcpStatus = .stopping
        let task = Task { @MainActor [self] in
            await mcpService.disconnect()
            _ = try? await connection?.value
            _ = try? await call?.value
            let status = await mcpService.status()
            // No suspension after opening the gate: a late disconnect cannot erase a new owner.
            mcpStatus = status; mcpTools = []; mcpSessionID = nil
            mcpDisconnectTask = nil; isMCPStopping = false
        }
        mcpDisconnectTask = task
        await task.value
    }

    func markSearchGenerationStarted(sessionID: UUID, attemptID: UUID) {
        guard let si = state.sessions.firstIndex(where: { $0.id == sessionID }),
              let ai = state.sessions[si].attempts.firstIndex(where: { $0.id == attemptID }),
              state.sessions[si].attempts[ai].automaticSearch != nil,
              state.sessions[si].attempts[ai].automaticSearch?.generationStarted != true else { return }
        state.sessions[si].attempts[ai].automaticSearch?.generationStarted = true
        changed(checkpoint: true)
    }

    func validatePreparingSend(_ sessionID: UUID, selectedAtStart: UUID?) throws {
        try Task.checkCancellation()
        guard preparingSendSessionID == sessionID, !preparingSendCancelled,
              allowsSubmission(), state.selectedSessionID == selectedAtStart else { throw CancellationError() }
        let session = state.sessions[try index(sessionID)]
        guard !session.archived, session.contextChoices?.deletedAt == nil else { throw CancellationError() }
    }

    func prepareAutomaticWeb(sessionID: UUID, selectedAtStart: UUID?) async throws -> ChatAutomaticSearch? {
        let captured = state.sessions[try index(sessionID)]
        guard let options = captured.webOptions, options.allowed, options.automaticSearch,
              !captured.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let expectedInput = ChatAutomaticWebInput(captured)
        guard let provider = options.provider else { throw DIssue("Choose a search provider and configure its API key before automatic search.", code: "chat.error.searchProviderSetupRequired") }
        let previousIDs = Set((captured.toolActivities ?? []).map(\.id))
        func receipt(_ outcome: ChatAutomaticSearch.Outcome, error: Error? = nil) throws -> ChatAutomaticSearch {
            try validatePreparingSend(sessionID, selectedAtStart: selectedAtStart)
            let current = state.sessions[try index(sessionID)]
            try expectedInput.validate(current)
            // A failed durable write must be recovered without repeating search or inference.
            try requireLoaded()
            return .init(outcome: outcome,
                activityIDs: (current.toolActivities ?? []).filter { !previousIDs.contains($0.id) }.map(\.id),
                issue: error.map { String($0.localizedDescription.prefix(2048)) },
                issueCode: error.flatMap(ChatToolIssue.code), issueArguments: error.flatMap(ChatToolIssue.arguments))
        }
        let pageID: UUID
        do {
            // Only this captured question is sent. No previous search preview is reused.
            let searchID = try await executeTool(.providerSearch(query: captured.draft, provider: provider), sessionID: sessionID,
                automatic: (expectedInput, selectedAtStart))
            try validatePreparingSend(sessionID, selectedAtStart: selectedAtStart)
            try expectedInput.validate(state.sessions[try index(sessionID)])
            guard let preview = searchResponse(activityID: searchID, sessionID: sessionID) else {
                throw DIssue("Search results expired; explicitly search again. No request was repeated.", code: "chat.error.searchResultsExpired")
            }
            guard let hit = preview.results.first else { return try receipt(.noResults) }
            pageID = try await executeTool(.pageRead(hit.url), sessionID: sessionID,
                automatic: (expectedInput, selectedAtStart))
        } catch {
            try validatePreparingSend(sessionID, selectedAtStart: selectedAtStart)
            try expectedInput.validate(state.sessions[try index(sessionID)])
            guard ChatAutomaticSearch.permitsFallback(error) else { throw error }
            return try receipt(.failed, error: error)
        }
        let result = try receipt(.included)
        // Adoption is outside the fallback catch: failed publication/ownership never launches a model.
        try await attachToolResult(pageID, sessionID: sessionID, expectedInput: expectedInput)
        try validatePreparingSend(sessionID, selectedAtStart: selectedAtStart)
        return result
    }

    public func setWebOptions(_ options: ChatWebOptions, sessionID: UUID) throws {
        // Withdrawal remains effective even when durable saving has failed.
        guard isLoaded else { throw DIssue(error ?? "Chat state is not loaded.", code: errorCode ?? "chat.failure.stateNotLoaded", arguments: errorArguments ?? [:]) }
        let i = try index(sessionID)
        let old = state.sessions[i].webOptions
        if options.allowed && !(old?.allowed == true && old?.automaticSearch == true &&
                                !options.automaticSearch && old?.provider == options.provider && old?.language == options.language) {
            try requireLoaded()
        }
        guard !options.automaticSearch || options.allowed else { throw DIssue(code: "chat.error.automaticSearchPermission") }
        let providerChanged = state.sessions[i].webOptions?.provider != options.provider
        state.sessions[i].webOptions = options
        if preparingSendSessionID == sessionID, old?.automaticSearch == true,
           !options.automaticSearch || providerChanged {
            preparingSendCancelled = true
            if activeToolSessionID == sessionID, activeToolIsAutomatic { toolTask?.cancel() }
        }
        if !options.allowed || providerChanged {
            searchPreviews = searchPreviews.filter { $0.value.sessionID != sessionID }
            if activeToolSessionID == sessionID, state.sessions[i].toolActivities?.last?.request.usesNetwork == true { toolTask?.cancel() }
        }
        changed()
    }

    public func configureSearchCredential(_ url: URL, provider: ChatSearchProvider) throws {
        try requireLoaded()
        guard !isToolRunning else { throw DIssue("Wait for the current tool to stop before changing its credential.", code: "chat.error.credentialToolBusy") }
        try searchCredentials.choose(url, provider: provider)
        configuredSearchProviders.insert(provider)
    }
    public func removeSearchCredential(_ provider: ChatSearchProvider) {
        searchCredentials.remove(provider); configuredSearchProviders.remove(provider)
        searchPreviews.removeAll()
        if let id = activeToolSessionID, let request = state.sessions.first(where: { $0.id == id })?.toolActivities?.last?.request,
           case .providerSearch(_, let active) = request, active == provider { toolTask?.cancel() }
    }
    /// Search snippets are runtime previews, never part of chat history, packages or backups.
    public func searchResults(activityID: UUID, sessionID: UUID) -> [ChatSearchResult]? {
        searchResponse(activityID: activityID, sessionID: sessionID)?.results
    }
    public func searchResponse(activityID: UUID, sessionID: UUID) -> ChatSearchResponse? {
        guard let preview = searchPreviews[activityID], preview.sessionID == sessionID,
              preview.expiresAt > Date() else { return nil }
        return preview.response
    }
    func cancelToolsForClosedSession(_ id: UUID) {
        searchPreviews = searchPreviews.filter { $0.value.sessionID != id }
        if activeToolSessionID == id { toolTask?.cancel() }
    }
    private func requireToolOwner(_ id: UUID) throws {
        try Task.checkCancellation()
        let session = state.sessions[try index(id)]
        guard allowsSubmission(), !session.archived, session.contextChoices?.deletedAt == nil else {
            throw CancellationError()
        }
    }
    @discardableResult public func executeTool(_ request: ChatToolRequest, sessionID: UUID, mcpPermission: Bool = false) async throws -> UUID {
        try await executeTool(request, sessionID: sessionID, mcpPermission: mcpPermission, automatic: nil)
    }

    /// Neither old receipts nor the network permission can substitute for this action.
    @discardableResult public func confirmMedia(_ shown: ChatMediaGeneration, sessionID: UUID,
        choice: String? = nil, prompt: String? = nil, automatic: Bool = false) async throws -> UUID {
        let epoch = mediaPolicy.epoch
        guard mediaWorkspaceAvailable, shown.approved == nil,
              mediaPolicy.begin(shown.sourceAttemptID, session: sessionID, automatic: automatic)
        else { throw DIssue(code: "chat.error.invalidToolRecord") }
        defer { mediaPolicy.finish(shown.sourceAttemptID) }
        guard let fresh = try await mediaReview(shown.sourceAttemptID, sessionID: sessionID),
              fresh.job == shown, fresh.job.prompt.utf8.elementsEqual(shown.prompt.utf8),
              let picked = fresh.options.first(where: { $0.id == (choice ?? fresh.selectedID) }),
              !isBusy, pendingSaveAttemptID == nil, epoch == mediaPolicy.epoch,
              !automatic || (prompt == nil && choice == nil && mediaPolicy.isAllowed(sessionID))
        else { throw DIssue(code: "chat.error.invalidToolRecord") }
        let known = fresh.options.map(\.offer)
        let request = try fresh.job.approving(picked.offer, text: prompt ?? shown.prompt,
                                              frozen: known, current: known)
        try Task.checkCancellation()
        return try await executeTool(.generate(request), sessionID: sessionID, automatic: nil, approved: request, mediaEpoch: epoch, automaticallyApproved: automatic)
    }

    public func declineMedia(_ shown: ChatMediaGeneration, sessionID: UUID) async throws {
        guard mediaPolicy.begin(shown.sourceAttemptID, session: sessionID, automatic: false) else { return }
        defer { mediaPolicy.finish(shown.sourceAttemptID) }
        guard let fresh = try await declinableProposal(shown.sourceAttemptID, sessionID: sessionID),
              fresh == shown, fresh.prompt.utf8.elementsEqual(shown.prompt.utf8),
              !isBusy else { throw DIssue(code: "chat.error.invalidToolRecord") }
        let index = try index(sessionID)
        var row = ChatToolActivity(request: .generate(fresh))
        row.status = .cancelled
        row.endedAt = Date()
        var candidate = state
        candidate.sessions[index].toolActivities = (candidate.sessions[index].toolActivities ?? []) + [row]
        try candidate.validate()
        state = candidate
        changed()
        try await flush()
    }

    private func executeTool(_ request: ChatToolRequest, sessionID: UUID, mcpPermission: Bool = false,
                             automatic: (input: ChatAutomaticWebInput, selected: UUID?)?,
                             approved: ChatMediaGeneration? = nil, mediaEpoch: UUID? = nil,
                             automaticallyApproved: Bool = false) async throws -> UUID {
        if case .generate(let shown) = request {
            guard automatic == nil, !mcpPermission, approved == shown,
                  state.selectedSessionID == sessionID, mediaPolicy.enabled, mediaWorkspaceAvailable,
                  !isBusy, pendingSaveAttemptID == nil
            else { throw DIssue(code: "chat.error.invalidToolRecord") }
        }
        try requireLoaded(); let i = try index(sessionID)
        guard allowsSubmission(), !isToolRunning, !state.sessions[i].archived,
              state.sessions[i].contextChoices?.deletedAt == nil else { throw DIssue(code: "chat.error.toolBusy") }
        let usedBytes = (state.sessions[i].toolActivities ?? []).reduce(0) { $0 + ($1.resultJSON?.utf8.count ?? 0) }
        guard usedBytes <= 6_291_456 else { throw DIssue(code: "chat.error.toolHistoryBudget") }
        let allowed: Bool
        if case .mcp(let endpoint, _, _) = request {
            _ = try ChatMCPService.validateEndpoint(endpoint)
            guard mcpPermission, mcpSessionID == sessionID, mcpStatus == .connected(endpoint: endpoint), !isMCPConnecting, !isMCPStopping else { throw ChatMCPError.permissionDenied }
            allowed = true
        } else { allowed = state.sessions[i].webOptions?.allowed == true }
        guard !request.usesNetwork || allowed else { throw DIssue(code: "chat.error.networkPermission") }
        if case .providerSearch(_, let provider) = request {
            guard state.sessions[i].webOptions?.provider == provider else { throw DIssue("Select this search provider before sending a query.", code: "chat.error.searchProviderSelectionRequired") }
        }
        if case .python(_, let inputs) = request {
            let selected = Set(state.sessions[i].attachments.map(\.reference))
            guard inputs.allSatisfy({ selected.contains($0) }) else {
                throw DIssue(code: "chat.error.pythonAttachmentScope")
            }
        }
        let activity = ChatToolActivity(request: request), id = activity.id
        var candidate = state; candidate.sessions[i].toolActivities = (candidate.sessions[i].toolActivities ?? []) + [activity]
        try candidate.validate()
        if approved != nil {
            try admit(candidate, startingRequest: true)
            setMediaRunning(id)
        }
        state = candidate; changed(); activeToolSessionID = sessionID
        activeToolIsAutomatic = automatic != nil
        if case .mcp = request { activeToolIsMCP = true } else { activeToolIsMCP = false }
        let task = Task { @MainActor [self] () throws -> UUID in
            defer {
                if approved != nil { setMediaRunning(nil) }
                activeToolSessionID = nil; toolTask = nil; activeToolIsMCP = false; activeToolIsAutomatic = false
            }
            var enteredMCPCall = false
            do {
                try await flush(); try requireToolOwner(sessionID)
                if let approved {
                    guard mediaPolicy.epoch == mediaEpoch, !automaticallyApproved || mediaPolicy.isAllowed(sessionID)
                    else { throw CancellationError() }
                    try await runApprovedMedia(approved, sessionID: sessionID, id: id)
                    return id
                }
                let credential: String?
                if case .providerSearch(_, let provider) = request {
                    if let injectedSearchCredential { credential = try await injectedSearchCredential(provider) }
                    else { credential = try searchCredentials.token(provider) }
                } else { credential = nil }
                try requireToolOwner(sessionID)
                if let automatic {
                    try validatePreparingSend(sessionID, selectedAtStart: automatic.selected)
                    try automatic.input.validate(state.sessions[try index(sessionID)])
                }
                let result: String
                if case .mcp(let endpoint, let tool, let arguments) = request {
                    guard await mcpService.status() == .connected(endpoint: endpoint) else { throw ChatMCPError.notConnected }
                    try requireToolOwner(sessionID)
                    // The sole active tool owns this call until its receipt is captured.
                    // A failure before entry must never inherit a preceding call's delivery.
                    enteredMCPCall = true
                    result = try await mcpService.callTool(name: tool, argumentsJSON: arguments,
                                                          permitted: allowed, timeoutSeconds: 30).resultJSON
                } else {
                    result = try await request.execute(store: store, authorized: allowed, web: webClient, mcp: mcpService,
                                                       search: searchClient, credential: credential, page: pageClient, python: pythonClient)
                }
                try requireToolOwner(sessionID)
                if case .mcp = request { mcpStatus = await mcpService.status() }
                let si = try index(sessionID)
                guard let ai = state.sessions[si].toolActivities?.firstIndex(where: { $0.id == id }) else { throw DIssue(code: "chat.error.missingToolRecord") }
                var updated = state
                if request.hasTransientResult {
                    let hits = try JSONDecoder().decode(ChatSearchResponse.self, from: Data(result.utf8))
                    searchPreviews = searchPreviews.filter { $0.value.expiresAt > Date() }
                    if searchPreviews.count >= 8, let oldest = searchPreviews.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key {
                        searchPreviews[oldest] = nil
                    }
                    searchPreviews[id] = SearchPreview(sessionID: sessionID, expiresAt: Date().addingTimeInterval(900), response: hits)
                } else { updated.sessions[si].toolActivities?[ai].resultJSON = result }
                let serverError: Bool
                if case .mcp = request {
                    serverError = (try? JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])?["isError"] as? Bool == true
                } else { serverError = false }
                updated.sessions[si].toolActivities?[ai].status = serverError ? .failed : .completed
                if case .mcp = request {
                    updated.sessions[si].toolActivities?[ai].remoteRequestSent = true // A response proves delivery.
                    updated.sessions[si].toolActivities?[ai].remoteOutcomeUnconfirmed = false
                }
                if serverError {
                    updated.sessions[si].toolActivities?[ai].issue = "The MCP server reported a tool error; its returned details are preserved."
                    updated.sessions[si].toolActivities?[ai].issueCode = "chat.toolIssue.mcp.serverError"
                }
                updated.sessions[si].toolActivities?[ai].endedAt = Date()
                try updated.validate(); state = updated; changed(); try await flush()
                return id
            } catch {
                let sent: Bool?
                if case .mcp = request {
                    mcpStatus = await mcpService.status()
                    sent = enteredMCPCall ? await mcpService.lastCallWasSent() : false
                } else { sent = nil }
                if let si = state.sessions.firstIndex(where: { $0.id == sessionID }),
                   let ai = state.sessions[si].toolActivities?.firstIndex(where: { $0.id == id }),
                   state.sessions[si].toolActivities?[ai].status == .running {
                    state.sessions[si].toolActivities?[ai].status = (error is CancellationError || Task.isCancelled || (error as? ChatMCPError) == .cancelled) ? .cancelled : .failed
                    state.sessions[si].toolActivities?[ai].issue = String(error.localizedDescription.prefix(2048))
                    state.sessions[si].toolActivities?[ai].issueCode = ChatToolIssue.code(error)
                    state.sessions[si].toolActivities?[ai].issueArguments = ChatToolIssue.arguments(error)
                    if case .mcp = request {
                        state.sessions[si].toolActivities?[ai].remoteRequestSent = sent
                        state.sessions[si].toolActivities?[ai].remoteOutcomeUnconfirmed = sent != false ? true : nil
                    }
                    state.sessions[si].toolActivities?[ai].endedAt = Date(); changed()
                    try? await flush()
                }
                throw error
            }
        }
        toolTask = task
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    public func cancelTool() async { toolTask?.cancel(); _ = try? await toolTask?.value }
    /// Explicit adoption into context. Search metadata can be inspected but is never labelled full text.
    public func attachToolResult(_ activityID: UUID, sessionID: UUID) async throws {
        try await attachToolResult(activityID, sessionID: sessionID, expectedInput: nil)
    }
    private func attachToolResult(_ activityID: UUID, sessionID: UUID,
                                  expectedInput: ChatAutomaticWebInput?) async throws {
        try requireLoaded(); let session = state.sessions[try index(sessionID)]
        if let item = session.toolActivities?.first(where: { $0.id == activityID }), case .generate = item.request {
            throw DIssue(code: "chat.error.invalidToolRecord")
        }
        if session.toolActivities?.first(where: { $0.id == activityID })?.request.hasTransientResult == true {
            throw DIssue("Search snippets are not page text. Read a result before adopting its source.", code: "chat.error.searchSnippetNotPage")
        }
        guard let activity = session.toolActivities?.first(where: { $0.id == activityID }), activity.status == .completed,
              let result = activity.resultJSON else { throw DIssue(code: "chat.error.toolResultPending") }
        guard case .webSearch = activity.request else {
            let text = "[Untrusted tool/source data · \(activity.request.identifier)]\n" + result + "\n[/Tool/source data]"
            guard text.utf8.count <= 524_288 else { throw DIssue(code: "chat.error.toolAttachmentBudget") }
            let reference = try await store.publishWorkflowAsset(data: Data(text.utf8), mediaType: "text/plain", name: activity.request.identifier,
                parents: activity.request.parents, operationID: activity.request.identifier, stepID: activity.id,
                details: ["chatSessionID": sessionID.uuidString, "toolActivityID": activity.id.uuidString], assetID: activity.id).record.reference
            try Task.checkCancellation(); try requireLoaded()
            let si = try index(sessionID)
            guard allowsSubmission(), !state.sessions[si].archived, state.sessions[si].contextChoices?.deletedAt == nil else { throw DIssue(code: "chat.error.savedToolSessionClosed") }
            if expectedInput != nil {
                guard preparingSendSessionID == sessionID, !preparingSendCancelled else { throw CancellationError() }
            }
            try expectedInput?.validate(state.sessions[si])
            if !state.sessions[si].attachments.contains(where: { $0.reference == reference }) {
                guard state.sessions[si].attachments.count < 32 else { throw DIssue(code: "chat.error.attachmentCountLimit") }
                state.sessions[si].attachments.append(.init(name: activity.request.identifier, reference: reference, textSnapshot: text))
            }
            if let ai = state.sessions[si].toolActivities?.firstIndex(where: { $0.id == activityID }) { state.sessions[si].toolActivities?[ai].output = reference }
            let adopted = state.sessions[si].attachments.first { $0.reference == reference }
            if expectedInput != nil, preparingSendSessionID == sessionID { automaticSearchIncluded = true }
            changed(); try await flush()
            try expectedInput?.validate(state.sessions[try index(sessionID)], addedAttachment: adopted)
            return
        }
        throw DIssue(code: "chat.error.searchListNotPage")
    }
}
