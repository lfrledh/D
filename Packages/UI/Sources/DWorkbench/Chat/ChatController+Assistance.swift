import DInference
import CryptoKit
import Foundation
import Observation

extension ChatController {
    public func contextPreview(sessionID: UUID) throws -> ChatContextPlan {
        try requireLoaded(); let session = state.sessions[try index(sessionID)]
        if session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let user = try session.path(to: session.selectedLeafID).last, user.role == .user {
            return try contextPlan(session, path: session.path(to: user.parentID), prompt: user.text, attachments: user.attachments, excerpts: user.knowledgeExcerpts ?? [])
        }
        return try contextPlan(session, path: session.path(to: session.selectedLeafID), prompt: session.draft, attachments: session.attachments, excerpts: session.knowledgeExcerpts ?? [])
    }
    func contextPlan(_ session: ChatSession, path: [ChatMessage], prompt: String, attachments: [ChatAttachment], excerpts: [ChatKnowledgeExcerpt], automaticSearch: ChatAutomaticSearch? = nil, configuration: WorkflowNode? = nil) throws -> ChatContextPlan {
        let ids = Set(path.map(\.id)), choices = session.contextChoices
        var excluded = Set(choices?.excludedMessageIDs ?? []).intersection(ids)
        var extras: [String] = []
        try session.outputFormat?.validate()
        if let instruction = session.outputFormat?.promptInstruction { extras.append(instruction) }
        let memories = currentMemories(session)
        let latest = Dictionary(grouping: session.contextSummaries ?? [], by: \.id).compactMap { $0.value.max { $0.revision < $1.revision } }
        var covered = Set<UUID>(), uses = memories.map(ChatMemoryUse.init)
        for summary in latest.sorted(by: { $0.createdAt < $1.createdAt }) where summary.enabled {
            try summary.source.validateAncestor(of: session, path: path)
            guard covered.isDisjoint(with: summary.source.coveredMessageIDs) else { throw DIssue(code: "chat.error.overlappingSummaries") }
            covered.formUnion(summary.source.coveredMessageIDs)
            let priorUses = session.attempts.filter { summary.source.coveredMessageIDs.contains($0.assistantMessageID) }.flatMap { $0.memoryUses ?? [] }
            try validateMemoryUses(priorUses, session: session)
            for use in priorUses where !uses.contains(use) { uses.append(use) }
            extras.append("[Context summary \(summary.id), revision \(summary.revision), origin: \(summary.auxiliaryAttemptID == nil ? "user" : "model-generated")]\n\(summary.text)\n[/Context summary]")
        }
        guard uses.count <= 1024 else { throw DIssue(code: "chat.error.memorySourceBudget") }
        excluded.formUnion(covered)
        if !memories.isEmpty {
            extras.append("[Explicitly enabled memories]\n" + memories.map { "[\($0.scope)] \($0.text)" }.joined(separator: "\n") + "\n[/Memories]")
        }
        let adopted = (choices?.adopted ?? [:]).filter { ids.contains($0.key) && !excluded.contains($0.key) }
        let system = ([session.systemPrompt].filter { !$0.isEmpty } + extras).joined(separator: "\n\n")
        var plan = try ChatContextPlan.build(path: path, attempts: session.attempts, prompt: prompt,
            attachments: attachments, system: system, adopted: adopted, excluded: excluded, knowledgeExcerpts: excerpts, automaticSearch: automaticSearch,
            configuration: configuration ?? session.configuration)
        plan.memoryUses = uses
        plan.summaryUses = latest.filter(\.enabled)
        return plan
    }

    private func currentMemories(_ session: ChatSession) -> [ChatMemoryEntry] {
        guard !isTemporary else { return [] }
        let project = (state.memoryEntries ?? []).filter { $0.scope != .personal }
        return ChatMemoryEntry.activeProjection(project + personalMemories, enabledScopes: Set(session.memoryScopes ?? []))
    }
    func validateMemoryUses(_ uses: [ChatMemoryUse], session: ChatSession) throws {
        let current = currentMemories(session).map(ChatMemoryUse.init)
        guard uses.allSatisfy({ current.contains($0) }) else { throw DIssue(code: "chat.error.memoryReplayChanged") }
    }
    public func setMemoryScopes(_ scopes: [ChatMemoryScope], sessionID: UUID) throws {
        try requireLoaded(); let i = try index(sessionID)
        guard !isTemporary || scopes.isEmpty else { throw DIssue(code: "chat.error.temporaryMemoryRead") }
        guard Set(scopes).count == scopes.count, scopes.count <= 2,
              scopes.allSatisfy({ $0 == .personal || $0 == projectIdentity.map(ChatMemoryScope.project) }) else { throw DIssue(code: "chat.error.memoryScopeWrongProject") }
        var candidate = state
        candidate.sessions[i].memoryScopes = scopes
        try admit(candidate); state = candidate; changed()
    }
    /// Resolve only already loaded owners, using the frozen source identity.
    public func memorySourceConversationName(_ id: UUID) -> String? {
        if let session = state.sessions.first(where: { $0.id == id }) { return session.title }
        guard !isTemporary, let owner = personalMemoryProvider(), owner !== self, owner.isLoaded else { return nil }
        return owner.state.sessions.first(where: { $0.id == id })?.title
    }
    public func writeMemory(_ entry: ChatMemoryEntry) async throws {
        try requireLoaded(); try entry.validate()
        guard !isTemporary else { throw DIssue(code: "chat.error.temporaryMemoryWrite") }
        if entry.scope == .personal && !ownsPersonalMemory {
            guard let owner = personalMemoryProvider(), owner !== self else { throw DIssue(code: "chat.error.personalMemoryOwnerNotReady") }
            try await owner.writeMemory(entry); return
        }
        guard entry.scope == .personal || entry.scope == projectIdentity.map(ChatMemoryScope.project) else { throw DIssue(code: "chat.error.memoryWrongProject") }
        let versions = (state.memoryEntries ?? []).filter { $0.id == entry.id }
        if let previous = versions.max(by: { $0.revision < $1.revision }) {
            guard previous.forgottenAt == nil, previous.scope == entry.scope, previous.source == entry.source,
                  previous.createdAt == entry.createdAt, previous.revision < UInt64.max, entry.revision == previous.revision + 1 else { throw DIssue(code: "chat.error.memoryVersionStale") }
        } else { guard entry.revision == 1 else { throw DIssue(code: "chat.error.memoryInitialVersion") } }
        var candidate = state; candidate.memoryEntries = (candidate.memoryEntries ?? []) + [entry]
        try admit(candidate); state = candidate; changed(); try await flush()
    }
    public func writeSummary(text: String, sessionID: UUID, replacingID: UUID? = nil, enabled: Bool = false) throws {
        try requireLoaded(); let i = try index(sessionID), session = state.sessions[i]
        let value: ChatContextSummary
        if let replacingID {
            guard let old = session.contextSummaries?.filter({ $0.id == replacingID }).max(by: { $0.revision < $1.revision }) else { throw DIssue(code: "chat.error.summaryToEditMissing") }
            value = try old.edited(text: text)
        } else {
            let path = try session.path(to: session.selectedLeafID)
            let excluded = Set(session.contextChoices?.excludedMessageIDs ?? [])
            let source = try ChatContextSource.capture(session: session, coveredMessageIDs: path.map(\.id).filter { !excluded.contains($0) })
            value = try .init(text: text, source: source, enabled: enabled)
        }
        var candidate = state
        candidate.sessions[i].contextSummaries = (session.contextSummaries ?? []) + [value]
        try admit(candidate); state = candidate; changed()
    }
    public func setSummaryEnabled(_ id: UUID, enabled: Bool, sessionID: UUID) throws {
        try requireLoaded(); let i = try index(sessionID), session = state.sessions[i]
        guard let old = session.contextSummaries?.filter({ $0.id == id }).max(by: { $0.revision < $1.revision }) else { throw DIssue(code: "chat.error.missingSummary") }
        if enabled { try old.source.validateAncestor(of: session, path: session.path(to: session.selectedLeafID)) }
        var candidate = state
        candidate.sessions[i].contextSummaries = (session.contextSummaries ?? []) + [try old.settingEnabled(enabled)]
        try admit(candidate); state = candidate; changed()
    }
    public func appendAssistanceFollowUp(_ text: String, executionID: UUID, sessionID: UUID) throws {
        try requireLoaded(); let i = try index(sessionID), current = state.sessions[i]
        guard !current.archived, current.contextChoices?.deletedAt == nil,
              let execution = current.assistanceExecutions?.first(where: { $0.id == executionID }),
              case .followUps(let questions) = execution.record.result, questions.contains(text) else {
            throw DIssue(code: "chat.error.suggestionWrongConversation")
        }
        try execution.record.source.validate(current: current)
        try updateDraft(current.draft + (current.draft.isEmpty ? "" : "\n") + text, sessionID: sessionID)
    }
    public func setAssistanceOptions(_ options: ChatAssistanceOptions, sessionID: UUID) throws {
        try requireLoaded(); try options.validate()
        guard !isTemporary || options.memoryTarget == nil else { throw DIssue(code: "chat.error.temporaryMemoryExtraction") }
        guard options.memoryTarget == nil || options.memoryTarget == .personal ||
              options.memoryTarget == projectIdentity.map(ChatMemoryScope.project) else { throw DIssue(code: "chat.error.assistanceMemoryScope") }
        let i = try index(sessionID)
        if let limit = state.sessions[i].configuration?.parameters["maximumOutputTokens"]?.integer {
            for kind in ChatAssistanceKind.allCases where options.isEnabled(kind) {
                guard options.outputTokenBudgets.value(for: kind) <= limit else { throw DIssue(code: "chat.error.assistanceBudget") }
            }
        }
        var candidate = state
        candidate.sessions[i].assistanceOptions = options
        try admit(candidate); state = candidate; changed()
    }
    static func endingAssistance(_ old: ChatAssistanceRecord, status: ChatAssistanceStatus, endedAt: Date = Date(),
                                        output: WorkflowAssetReference? = nil, result: ChatAssistanceResult? = nil,
                                        issue: String? = nil, issueCode: String? = nil, issueArguments: [String: String]? = nil) throws -> ChatAssistanceRecord {
        try .init(id: old.id, kind: old.kind, source: old.source, createdAt: old.createdAt,
                  endedAt: endedAt, status: status, output: output, result: result, issue: issue, issueCode: issueCode, issueArguments: issueArguments,
                  maximumOutputTokens: old.maximumOutputTokens)
    }
    /// Called once on successful primary completion, never on view appearance or sidebar selection.
    func scheduleAssistance(sessionID: UUID) {
        guard allowsSubmission(), assistanceTask == nil, assistanceRetryTask == nil, !isAssisting, pendingAssistanceSaveID == nil,
              state.sessions.first(where: { $0.id == sessionID })?.assistanceOptions != nil else { return }
        assistanceCancelled = false; activeAssistanceSessionID = sessionID
        assistancePhaseSessionID = sessionID; assistanceDisplayPhase = .idle; assistancePhase = ""
        assistanceTask = Task { [self] in
            defer { assistanceTask = nil; activeAssistanceSessionID = nil
                    if pendingAssistanceSaveID == nil { assistanceServices = nil } }
            do { try await performAssistance(sessionID: sessionID) }
            catch { assistancePhase = error.localizedDescription; assistancePhaseCode = ChatToolIssue.code(error); assistancePhaseArguments = ChatToolIssue.arguments(error); assistanceDisplayPhase = assistanceCancelled ? .cancelled : .failed }
        }
    }
    public func runAssistance(sessionID: UUID) throws {
        try requireLoaded()
        guard !isRunning, !isAssisting, pendingAssistanceSaveID == nil, allowsSubmission() else {
            throw DIssue(code: "chat.error.assistanceBusy")
        }
        _ = try index(sessionID); scheduleAssistance(sessionID: sessionID)
    }
    public func waitForAssistance() async { await assistanceTask?.value }
    public func cancelAssistance() async {
        guard isAssisting || assistanceRetryTask != nil || pendingAssistanceSaveID != nil else { return }
        assistanceCancelled = true
        await assistanceServices?.cancel()
        await assistanceTask?.value
        _ = try? await assistanceRetryTask?.value
        assistanceDisplayPhase = pendingAssistanceSaveID == nil ? .cancelled : .savePending
    }
    private func assistanceSource(_ session: ChatSession) throws -> ChatContextSource {
        let excluded = Set(session.contextChoices?.excludedMessageIDs ?? [])
        return try .capture(session: session, coveredMessageIDs: session.path(to: session.selectedLeafID).map(\.id).filter { !excluded.contains($0) })
    }
    private func memoryFingerprint() throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode((state.memoryEntries ?? []).filter { $0.scope != .personal } + personalMemories)
        return DChecksum.sha256(data)
    }
    private func assistanceIsCurrent(_ execution: ChatAssistanceExecution, sessionID: UUID) throws -> Int {
        let i = try index(sessionID), current = state.sessions[i]
        guard allowsSubmission(), !assistanceCancelled, !current.archived, current.contextChoices?.deletedAt == nil,
              current.assistanceOptions == execution.options else { throw DIssue(code: "chat.error.assistanceAuthorizationChanged") }
        try execution.record.source.validate(current: current)
        return i
    }
    private func performAssistance(sessionID: UUID) async throws {
        let captured = state.sessions[try index(sessionID)]
        guard let options = captured.assistanceOptions, let originalNode = captured.configuration,
              !captured.archived, captured.contextChoices?.deletedAt == nil else { return }
        let source = try assistanceSource(captured)
        let path = try captured.path(to: captured.selectedLeafID)
        var modelContext = captured
        // Auxiliary output is not a transcript message. Keep actual source media and adopted text,
        // but do not recursively summarize summaries or silently read long-term memories.
        modelContext.outputFormat = nil; modelContext.contextSummaries = nil; modelContext.memoryScopes = []
        for kind in ChatAssistanceKind.allCases where options.isEnabled(kind) {
            if assistanceCancelled { return }
            let current = state.sessions[try index(sessionID)]
            try source.validate(current: current)
            guard current.assistanceOptions == options, allowsSubmission(), !current.archived,
                  current.contextChoices?.deletedAt == nil else { return }
            if current.assistanceExecutions?.contains(where: { $0.record.kind == kind && $0.record.source == source }) == true { continue }
            if kind == .title && current.contextChoices?.manuallyNamed == true { continue }
            let budget = options.outputTokenBudgets.value(for: kind)
            guard budget <= (originalNode.parameters["maximumOutputTokens"]?.integer ?? 0) else {
                throw DIssue(code: "chat.error.assistanceBudgetSubmit")
            }
            if kind == .summary {
                let estimate = try contextPlan(modelContext, path: path, prompt: "", attachments: [], excerpts: []).estimatedTokens
                if estimate < options.summaryThresholdEstimatedTokens { continue }
            }
            let memoryVersion = try memoryFingerprint()
            modelContext.systemPrompt = kind.promptInstruction
            var node = originalNode; node.parameters["maximumOutputTokens"] = .integer(budget)
            let preparation = try await prepared(path, session: modelContext,
                prompt: "Return the requested value for the preceding source conversation. Its original system rules were:\n" + captured.systemPrompt,
                attachments: [], node: node, excerpts: [])
            let record = try ChatAssistanceRecord(kind: kind, source: source, status: .running, maximumOutputTokens: budget)
            let execution = ChatAssistanceExecution(record: record, options: options, node: preparation.0,
                messagesJSON: preparation.1, inputs: preparation.2, originalTags: captured.contextChoices?.tags ?? [],
                memoryFingerprint: memoryVersion)
            let i = try assistanceIsCurrent(execution, sessionID: sessionID)
            var candidate = state
            candidate.sessions[i].assistanceExecutions = (candidate.sessions[i].assistanceExecutions ?? []) + [execution]
            try candidate.validate(); state = candidate; changed()
            do {
                try await flush()
                _ = try assistanceIsCurrent(execution, sessionID: sessionID)
                let service = try makeServices(); assistanceServices = service
                try service.useBackgroundLanguageAdmission(); try service.beginPlan()
                assistancePhase = "辅助任务：" + kind.rawValue; assistanceDisplayPhase = .running(kind)
                let result = try await service.executeCall(.init(node: execution.node, stepID: execution.id, inputs: execution.inputs))
                guard case .outputs(let values) = result, let raw = values["raw"]?.asset ?? values["output"]?.asset else {
                    throw DIssue(code: "chat.error.assistanceMissingText")
                }
                try await finishAssistance(execution, reference: raw)
                assistanceServices = nil
            } catch {
                if let terminal = state.sessions.first(where: { $0.id == sessionID })?.assistanceExecutions?.first(where: { $0.id == execution.id })?.record,
                   terminal.status == .completed || (terminal.status == .stale && terminal.output != nil) {
                    // Application already occurred before a sidecar flush failed. Keep that truth
                    // and retain a save-only continuation, never re-apply generated content.
                    pendingAssistanceSaveID = execution.id
                    assistancePhase = "辅助结果处理记录尚未保存：" + error.localizedDescription; assistancePhaseCode = ChatToolIssue.code(error); assistancePhaseArguments = ChatToolIssue.arguments(error); assistanceDisplayPhase = .savePending
                    return
                }
                if assistanceServices?.hasPendingSaves == true { pendingAssistanceSaveID = execution.id }
                let raw = try? await store.workflowAssets(forStepID: execution.id).first
                let status: ChatAssistanceStatus = assistanceCancelled ? .cancelled :
                    ((try? assistanceIsCurrent(execution, sessionID: sessionID)) == nil ? .stale : .failed)
                try setAssistanceRecord(Self.endingAssistance(record, status: status, output: raw,
                    issue: error.localizedDescription, issueCode: ChatToolIssue.code(error), issueArguments: ChatToolIssue.arguments(error)), sessionID: sessionID)
                try? await flush()
                assistancePhase = error.localizedDescription; assistancePhaseCode = ChatToolIssue.code(error); assistancePhaseArguments = ChatToolIssue.arguments(error); assistanceDisplayPhase = pendingAssistanceSaveID != nil ? .savePending : (status == .cancelled ? .cancelled : status == .stale ? .retained : .failed)
                if pendingAssistanceSaveID != nil || assistanceCancelled || status == .stale { return }
            }
        }
    }
    private func setAssistanceRecord(_ record: ChatAssistanceRecord, sessionID: UUID) throws {
        let i = try index(sessionID)
        guard let j = state.sessions[i].assistanceExecutions?.firstIndex(where: { $0.id == record.id }) else { throw DIssue(code: "chat.error.missingAssistanceRecord") }
        state.sessions[i].assistanceExecutions![j].record = record; changed()
    }
    private func finishAssistance(_ execution: ChatAssistanceExecution, reference: WorkflowAssetReference) async throws {
        let response = try await assistanceServices?.readLanguageResponse(reference)
        guard let response, response.finishReason == .stop, response.toolCalls.isEmpty, let text = response.finalText else {
            throw DIssue(code: "chat.error.incompleteAssistance")
        }
        let result = try ChatAssistanceResult.parse(text, as: execution.record.kind)
        let i = try assistanceIsCurrent(execution, sessionID: execution.record.source.sessionID)
        var candidate = state
        switch result {
        case .summary(let text):
            // Model-generated origin remains visible; enabling authorizes future use, not deletion.
            let summary = try ChatContextSummary(id: execution.id, text: text, source: execution.record.source,
                auxiliaryAttemptID: execution.id, enabled: false)
            candidate.sessions[i].contextSummaries = (candidate.sessions[i].contextSummaries ?? []) + [summary]
        case .title(let title):
            if candidate.sessions[i].contextChoices?.manuallyNamed != true { candidate.sessions[i].title = title }
        case .tags(let tags):
            if (candidate.sessions[i].contextChoices?.tags ?? []) == execution.originalTags {
                var choices = candidate.sessions[i].contextChoices ?? .init(); choices.tags = tags
                candidate.sessions[i].contextChoices = choices
            }
        case .followUps: break // Visible suggestions only; never submitted automatically.
        case .memory: break // Commit the scoped batch only after every source and consent check.
        }
        try candidate.validate()
        if case .memory(let values) = result {
            guard try memoryFingerprint() == execution.memoryFingerprint,
                  let scope = execution.options.memoryTarget, let acceptance = execution.options.requestedMemoryAcceptance else {
                throw DIssue(code: "chat.error.memoryChangedDuringExtraction")
            }
            let owner: ChatController
            if scope == .personal && !ownsPersonalMemory {
                guard let personal = personalMemoryProvider() else { throw DIssue(code: "chat.error.personalMemoryNotReady") }
                owner = personal
            } else { owner = self }
            try owner.requireLoaded()
            var memoryCandidate = owner.state
            for (offset, text) in values.enumerated() {
                let digest = Array(DChecksum.digest(Data("\(execution.id.uuidString):\(offset)".utf8)).prefix(16))
                let id = UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                    digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
                memoryCandidate.memoryEntries = (memoryCandidate.memoryEntries ?? []) + [try .init(id: id, text: text,
                    scope: scope, source: .chat(execution.record.source), acceptance: acceptance, enabled: false)]
            }
            try memoryCandidate.validate()
            if owner === self { candidate.memoryEntries = memoryCandidate.memoryEntries }
            else {
                let j = candidate.sessions[i].assistanceExecutions!.firstIndex { $0.id == execution.id }!
                // Keep the exact new values, including stable IDs, before any persistence await.
                candidate.sessions[i].assistanceExecutions![j].pendingMemoryEntries = Array((memoryCandidate.memoryEntries ?? []).suffix(values.count))
            }
        }
        guard let j = candidate.sessions[i].assistanceExecutions?.firstIndex(where: { $0.id == execution.id }) else {
            throw DIssue(code: "chat.error.missingAssistanceReceipt")
        }
        candidate.sessions[i].assistanceExecutions![j].record = try Self.endingAssistance(execution.record,
            status: .completed, output: reference, result: result)
        // The scoped application and completed receipt become visible before any await. A failed
        // flush keeps both with a save-only retry; cross-store commits are not claimed atomic.
        state = candidate; changed()
        if state.sessions[i].assistanceExecutions?[j].pendingMemoryEntries != nil {
            // Persist the continuation in this project first. It must survive another owner's disk failure.
            try await flush()
            try await persistAssistanceMemory(executionID: execution.id, sessionID: execution.record.source.sessionID)
        }
        try await flush()
        assistancePhase = "辅助结果已保存"; assistanceDisplayPhase = .saved
    }
    private func persistAssistanceMemory(executionID: UUID, sessionID: UUID) async throws {
        let i = try index(sessionID)
        guard let j = state.sessions[i].assistanceExecutions?.firstIndex(where: { $0.id == executionID }),
              let entries = state.sessions[i].assistanceExecutions?[j].pendingMemoryEntries else { return }
        let execution = state.sessions[i].assistanceExecutions![j]
        guard let owner = personalMemoryProvider() else { throw DIssue(code: "chat.error.personalMemorySaveOwner") }
        guard owner.isLoaded else { throw DIssue(code: "chat.error.personalMemoryNotLoaded") }
        let missing = entries.contains { entry in !(owner.state.memoryEntries ?? []).contains { $0.id == entry.id } }
        if missing {
            do {
                _ = try assistanceIsCurrent(execution, sessionID: sessionID)
                guard try memoryFingerprint() == execution.memoryFingerprint else {
                    throw DIssue(code: "chat.error.memoryChangedBeforeSave")
                }
            } catch {
                // Revoke only the unapplied continuation. Preserve raw output and all existing
                // memory versions; no renewed consent is required merely to close or back up.
                state.sessions[i].assistanceExecutions![j].pendingMemoryEntries = nil
                state.sessions[i].assistanceExecutions![j].record = try Self.endingAssistance(execution.record,
                    status: .stale, output: execution.record.output, issue: error.localizedDescription, issueCode: ChatToolIssue.code(error), issueArguments: ChatToolIssue.arguments(error))
                changed()
                try await flush()
                return
            }
        }
        var candidate = owner.state
        for entry in entries {
            let versions = (candidate.memoryEntries ?? []).filter { $0.id == entry.id }
            if versions.isEmpty {
                candidate.memoryEntries = (candidate.memoryEntries ?? []) + [entry]
            } else {
                guard versions.contains(entry), versions.allSatisfy({ $0.scope == entry.scope && $0.source == entry.source }) else {
                    throw DIssue(code: "chat.error.personalMemoryIdentityConflict")
                }
                // Newer edited/forgotten revisions win. Never resurrect the pending old value.
            }
        }
        try candidate.validate(); owner.state = candidate; owner.changed()
        // A prior transient save error is retried by flush; requireLoaded otherwise keeps edits safe.
        try await owner.flush()
        let current = try index(sessionID)
        guard let currentIndex = state.sessions[current].assistanceExecutions?.firstIndex(where: { $0.id == executionID }) else {
            throw DIssue(code: "chat.error.assistanceSaveReceiptChanged")
        }
        state.sessions[current].assistanceExecutions![currentIndex].pendingMemoryEntries = nil; changed()
    }
    public func retryAssistanceSave() async throws {
        if let task = assistanceRetryTask { try await task.value; return }
        guard !isAssisting, let id = pendingAssistanceSaveID,
              let execution = state.sessions.flatMap({ $0.assistanceExecutions ?? [] }).first(where: { $0.id == id }) else { return }
        activeAssistanceSessionID = execution.record.source.sessionID
        assistancePhaseSessionID = execution.record.source.sessionID; assistanceDisplayPhase = .savePending
        let task = Task { @MainActor [self] in
            if execution.record.status == .completed || (execution.record.status == .stale && execution.record.output != nil) {
                try await persistAssistanceMemory(executionID: id, sessionID: execution.record.source.sessionID)
                try await flush()
            } else {
                guard let service = assistanceServices else { throw DIssue(code: "chat.error.pendingTextOwnerMissing") }
                let values: [String: WorkflowValue]
                do { values = try await service.retryQuickPublications(.init(node: execution.node, stepID: id, inputs: execution.inputs)) }
                catch {
                    if !service.hasPendingSaves {
                        try setAssistanceRecord(Self.endingAssistance(execution.record, status: .failed,
                            issue: "原文发布已终止，不能继续重试：" + error.localizedDescription, issueCode: ChatToolIssue.code(error), issueArguments: ChatToolIssue.arguments(error)), sessionID: execution.record.source.sessionID)
                        pendingAssistanceSaveID = nil; assistanceServices = nil
                        try await flush()
                    }
                    throw error
                }
                guard let raw = values["raw"]?.asset ?? values["output"]?.asset else { throw DIssue(code: "chat.error.assistanceSaveMissingText") }
                do { try await finishAssistance(execution, reference: raw) }
                catch {
                    if state.sessions.flatMap({ $0.assistanceExecutions ?? [] }).first(where: { $0.id == id })?.record.status == .completed { throw error }
                    try setAssistanceRecord(Self.endingAssistance(execution.record, status: .stale, output: raw,
                        issue: error.localizedDescription, issueCode: ChatToolIssue.code(error), issueArguments: ChatToolIssue.arguments(error)), sessionID: execution.record.source.sessionID)
                    try await flush()
                }
            }
            pendingAssistanceSaveID = nil; assistanceServices = nil
            let saved = state.sessions.flatMap { $0.assistanceExecutions ?? [] }.first { $0.id == id }?.record
            assistancePhase = saved?.status == .stale ? (saved?.issue ?? "辅助结果已保留，未采用。") : "辅助结果已保存"
            assistancePhaseCode = saved?.status == .stale ? saved?.issueCode : nil
            assistancePhaseArguments = saved?.status == .stale ? saved?.issueArguments : nil
            assistanceDisplayPhase = saved?.status == .stale ? .retained : .saved
        }
        assistanceRetryTask = task
        defer { assistanceRetryTask = nil; activeAssistanceSessionID = nil }
        try await task.value
    }
}
