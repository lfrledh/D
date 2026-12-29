import DInference
import CryptoKit
import Foundation
import Observation

extension ChatController {
    /// Some backends saved the submitted request with the asset, but did not emit an execution receipt.
    func frozenModelReferences(for attempt: ChatAttempt) async throws -> [ModelReference] {
        let receipts = (attempt.executionRecords ?? []).map(\.model)
        guard receipts.isEmpty, let ref = attempt.output else { return receipts }
        let snapshot = try await store.assetMetadataSnapshot(id: ref.assetID, reference: ref)
        guard let item = snapshot.record, let request = item.storedRequest?.header else { return [] }
        guard ref.kind == .text, item.stepID == attempt.id, item.operationID == attempt.node.operationID,
              request.id == attempt.id, request.input.capability == .textGeneration else {
            throw DIssue(code: "workflow.issue.modelIdentityMismatch")
        }
        return [request.model]
    }

    /// The caller previews the same bytes before explicitly accepting any reported losses.
    @discardableResult public func importConversation(_ data: Data, title: String,
                                                       allowingLosses: Bool, importID: UUID = UUID(),
                                                       selectedConversationIndex: Int? = nil,
                                                       defaultTitle: String = "Imported conversation") async throws -> UUID {
        guard isLoaded else { throw DIssue(error ?? "Chat history has not loaded.", code: errorCode ?? "chat.failure.stateNotLoaded", arguments: errorArguments ?? [:]) }
        guard allowsSubmission(), !isDiscarding else { throw DIssue(code: "chat.error.sessionClosing") }
        let preview = try ChatInterchange.previewImport(data, selectedConversationIndex: selectedConversationIndex)
        let imported = try preview.accept(allowingLosses: allowingLosses)
        let digest = DChecksum.sha256(data)
        if let existing = state.sessions.first(where: { $0.id == importID }) {
            guard !existing.messages.isEmpty, existing.messages.allSatisfy({ $0.importedSource?.sourceSHA256 == digest &&
                $0.importedSource?.format == imported.format && $0.importedSource?.version == imported.version &&
                $0.importedSource?.conversationIndex == preview.conversationIndex }) else { throw DIssue("Import identity conflicts with an existing conversation.", code: "chat.error.importIdentityConflict") }
            try await flush(); return importID // Retry saving the already created transcript, never create it twice.
        }
        try requireLoaded() // A new import cannot bypass an unresolved save failure.
        var session = ChatSession(id: importID, title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultTitle : title)
        session.systemPrompt = imported.systemPrompt
        session.importLossDetails = imported.acknowledgedLosses
        session.importLossNotes = imported.acknowledgedLosses.map { $0.location + ": " + $0.reason }
        var parent: UUID?
        for item in imported.messages {
            let message = ChatMessage(parentID: parent, role: item.role == .user ? .user : .assistant,
                text: item.text, importedSource: .init(format: imported.format, version: imported.version,
                    sourceSHA256: digest, sourceIndex: item.sourceIndex, conversationIndex: preview.conversationIndex))
            session.messages.append(message); parent = message.id
        }
        session.selectedLeafID = parent
        var candidate = state; candidate.sessions.append(session); candidate.selectedSessionID = session.id
        try admit(candidate)
        invalidatePreparingSendForSelection(session.id)
        state = candidate; changed(); try await flush()
        return session.id
    }

    public func exportSelectedPath(sessionID: UUID, markdown: Bool = true, labels: ChatInterchange.ExportLabels = .english) throws -> String {
        try requireReadable(); let session = state.sessions[try index(sessionID)]
        let path = try session.path(to: session.selectedLeafID)
        return path.map { message in
            let answer = session.selectedAnswer(messageID: message.id)
            let attempt = answer?.attempt ?? message.attemptID.flatMap { id in session.attempts.first { $0.id == id } }
            let body = message.textForUse(attempt: attempt, selectedAnswer: answer)
            return markdown ? "## \(message.role == .user ? labels.user : labels.assistant)\n\n\(body)" : "\(message.role == .user ? labels.user : labels.assistant):\n\(body)"
        }.joined(separator: "\n\n")
    }
    /// A copied, editable artifact; the original answer and its adopted version stay immutable.
    public func artifactFromAnswer(_ messageID: UUID, sessionID: UUID, name: String = "Chat response") async throws -> ChatArtifactContent {
        let snapshot = state.sessions[try index(sessionID)].selectedAnswer(messageID: messageID)
        guard let answer = snapshot else { throw DIssue(code: "chat.error.chooseOrAdoptAnswer") }
        let source = try await saveAssistantFinal(messageID, sessionID: sessionID, name: name)
        return .init(sessionID: sessionID, title: name, kind: .markdown, text: answer.text, source: source)
    }

    /// Opens one explicit Python output in the existing artifact editor; never sends a message.
    public func artifactFromPython(_ activityID: UUID, outputIndex: Int, sessionID: UUID) async throws -> ChatArtifactContent {
        try requireLoaded()
        let session = state.sessions[try index(sessionID)]
        guard allowsSubmission(), !session.archived, session.contextChoices?.deletedAt == nil,
              let activity = session.toolActivities?.first(where: { $0.id == activityID }),
              activity.status == .completed, let json = activity.resultJSON,
              case .python(let code, let inputs) = activity.request else {
            throw DIssue(code: "chat.error.chooseCompletedAnalysis")
        }
        let result = try JSONDecoder().decode(ChatPythonResult.self, from: Data(json.utf8))
        guard result.outputs.indices.contains(outputIndex) else { throw DIssue(code: "chat.error.missingAnalysisArtifact") }
        let item = result.outputs[outputIndex]
        func identifier(_ suffix: String) -> UUID {
            let bytes = Array(DChecksum.digest(Data("d.chat.python:\(activityID):\(suffix)".utf8)).prefix(16))
            return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                               bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        }
        let artifactID = identifier("output-\(outputIndex)")
        if let saved = (session.artifacts ?? []).filter({ $0.id == artifactID }).max(by: { $0.revision < $1.revision }) {
            return saved
        }
        struct Receipt: Encodable {
            let code: String
            let inputSHA256: [String]
            let pythonVersion: String
            let runtimeVersion: String
            let engine: String
            let resultSHA256: String
        }
        let receipt = Receipt(code: code, inputSHA256: inputs.map(\.sha256), pythonVersion: result.pythonVersion,
                              runtimeVersion: result.runtimeVersion, engine: result.engine,
                              resultSHA256: DChecksum.sha256(Data(json.utf8)))
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(receipt)
        guard data.count <= 1_048_576 else { throw DIssue(code: "chat.error.executionProvenanceBudget") }
        let source = try await store.publishWorkflowAsset(data: data, mediaType: "text/plain", name: creationText("chat.source.pythonExecution", "Python execution"),
            parents: inputs, operationID: "d.chat.python.receipt.v1", stepID: activityID,
            details: ["chatSessionID": sessionID.uuidString, "toolActivityID": activityID.uuidString],
            assetID: identifier("receipt")).record.reference
        try Task.checkCancellation(); try requireLoaded()
        let current = state.sessions[try index(sessionID)]
        guard allowsSubmission(), !current.archived, current.contextChoices?.deletedAt == nil,
              current.toolActivities?.first(where: { $0.id == activityID }) == activity else {
            throw DIssue(code: "chat.error.analysisTargetChanged")
        }
        return .init(id: artifactID, sessionID: sessionID, title: item.name, kind: item.kind, text: item.text, source: source)
    }

    /// Store owns immutable bytes; ChatState retains the editable version history.
    /// A failed sidecar save is retried with the same publication identity.
    public func saveArtifact(_ content: ChatArtifactContent) async throws -> ChatArtifactContent {
        guard isLoaded else { throw DIssue(error ?? "聊天记录尚未读取。", code: errorCode ?? "chat.failure.stateNotLoaded", arguments: errorArguments ?? [:]) }
        try content.validate()
        guard allowsSubmission(), artifactSaves.insert(content.id).inserted else {
            throw DIssue(code: "chat.error.artifactSaveBusy")
        }
        defer { artifactSaves.remove(content.id) }
        let i = try index(content.sessionID)
        let versions = (state.sessions[i].artifacts ?? []).filter { $0.id == content.id }
        if let existing = versions.first(where: { $0.revision == content.revision }) {
            guard existing.title.utf8.elementsEqual(content.title.utf8), existing.kind == content.kind,
                  existing.text.utf8.elementsEqual(content.text.utf8), existing.source == content.source else {
                throw DIssue(code: "chat.error.artifactVersionConflict")
            }
            _ = try await store.workflowData(existing.output!)
            try await flush(); return existing
        }
        try requireLoaded() // Only a matching publication retry may bypass saveIssue.
        let previous = versions.max { $0.revision < $1.revision }
        guard (previous?.revision ?? 0) < Int.max, content.output == nil, content.revision == (previous?.revision ?? 0) + 1,
              previous == nil || previous?.source == content.source else {
            throw DIssue(code: "chat.error.artifactVersionChanged")
        }
        let digest = Array(DChecksum.digest(Data("d.chat.artifact:\(content.id):\(content.revision)".utf8)).prefix(16))
        let assetID = UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
        let parents = Array(Set([content.source, previous?.output].compactMap { $0 }))
        func budgetedState(_ saved: ChatArtifactContent) throws -> ChatState {
            var candidate = state
            let current = try index(content.sessionID)
            candidate.sessions[current].artifacts = (candidate.sessions[current].artifacts ?? []) + [saved]
            try candidate.validate()
            guard candidate.revision < UInt64.max else { throw DIssue(code: "chat.error.chatRevisionLimit") }
            if candidate.storageLimitBytes != nil {
                _ = try projected(candidate)
            }
            return candidate
        }
        var prospective = content
        prospective.output = .init(projectID: await store.snapshot().id, assetID: assetID,
            kind: .text, sha256: DChecksum.sha256(Data(content.text.utf8)))
        _ = try budgetedState(prospective)

        // All formats remain inert UTF-8 source assets. The saved kind determines
        // the explicit local preview, never executable file behavior.
        let output = try await store.publishWorkflowAsset(data: Data(content.text.utf8),
            mediaType: content.kind == .markdown ? "text/markdown" : "text/plain", name: content.title,
            parents: parents, operationID: "d.chat.artifact", stepID: content.id,
            details: ["chatSessionID": content.sessionID.uuidString, "artifactID": content.id.uuidString,
                      "artifactRevision": String(content.revision), "artifactKind": content.kind.rawValue], assetID: assetID).record.reference
        // Admission is checked before work starts. Once accepted, finish in this
        // immutable Store even while ProjectSession waits for this save to drain.
        // A closed Store or missing session still fails its own checks.
        var saved = content; saved.output = output
        state = try budgetedState(saved)
        changed(); try await flush()
        return saved
    }

    public func saveAssistantFinal(_ messageID: UUID, sessionID: UUID, name: String = "Chat response") async throws -> WorkflowAssetReference {
        try requireLoaded(); let session = state.sessions[try index(sessionID)]
        guard let answer = session.selectedAnswer(messageID: messageID) else {
            throw DIssue(code: "chat.error.adoptBeforeSave")
        }
        return try await publishAnswer(answer, messageID: messageID, sessionID: sessionID, name: name)
    }
    public func saveAnswerField(_ field: ChatAnswerField, assetID: UUID = UUID(), name: String = "Chat response field", sourceName: String = "Chat response") async throws -> WorkflowDatum {
        try requireLoaded(); let session = state.sessions[try index(field.sessionID)]
        guard allowsSubmission(), !session.archived, session.contextChoices?.deletedAt == nil else { throw DIssue(code: "chat.error.fieldConversationUnavailable") }
        try field.validateCurrent(session)
        let activity = try beginExternalActivity(); defer { endExternalActivity(activity) }
        // Freeze once before suspension. An edit during publication creates a new
        // answer; it never changes the explicitly selected version being saved.
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(field.value)
        guard bytes.count <= 1_048_576 else { throw DIssue(code: "chat.error.fieldCapacity") }
        let path = String(decoding: try encoder.encode(field.path), as: UTF8.self)
        // The provenance envelope adds structure: validate its complete budget
        // before publishing either answer or field, without loosening core limits.
        let prospective = WorkflowAssetReference(projectID: await store.snapshot().id, assetID: assetID,
            kind: .text, sha256: DChecksum.sha256(bytes))
        _ = try field.envelope(source: prospective)
        try Task.checkCancellation()
        let source = try await publishAnswer(field.answer, messageID: field.messageID, sessionID: field.sessionID, name: sourceName)
        try Task.checkCancellation()
        let output = try await store.publishWorkflowAsset(data: bytes, mediaType: "text/plain", name: name,
            parents: [source], operationID: "d.chat.save-field", stepID: assetID,
            details: ["chatSessionID": field.sessionID.uuidString, "chatMessageID": field.messageID.uuidString,
                      "answerAssetID": field.answer.assetID.uuidString, "fieldPathJSON": path,
                      "encoding": "D.WorkflowDatum.Codable.v1", "valueKind": field.value.kind.rawValue], assetID: assetID).record.reference
        return try field.envelope(source: output)
    }
    private func publishAnswer(_ answer: ChatSelectedAnswer, messageID: UUID, sessionID: UUID, name: String) async throws -> WorkflowAssetReference {
        var details = ["chatSessionID": sessionID.uuidString, "chatMessageID": messageID.uuidString]
        if let attempt = answer.attempt { details["chatAttemptID"] = attempt.id.uuidString }
        if let revision = answer.revisionID { details["chatRevisionID"] = revision.uuidString }
        if let source = answer.importedSource {
            details["importSourceSHA256"] = source.sourceSHA256
            details["importSourceIndex"] = String(source.sourceIndex)
            if let index = source.conversationIndex { details["importConversationIndex"] = String(index) }
        }
        return try await store.publishWorkflowAsset(data: Data(answer.text.utf8), mediaType: "text/plain", name: name,
            parents: answer.attempt?.output.map { [$0] } ?? [], operationID: "d.chat.save-final",
            stepID: answer.revisionID ?? answer.attempt?.id ?? messageID, details: details,
            assetID: answer.assetID).record.reference
    }
}

extension ChatController {
    @discardableResult
    static func recoverInterruptedWork(_ loaded: inout ChatState, at recoveryTime: Date) throws -> Bool {
        // A document may still contain a grant from before a failed
        // revocation. Never recover a live permission from those bytes.
        for i in loaded.sessions.indices where !loaded.sessions[i].isUnreadable {
            loaded.sessions[i].webOptions?.allowed = false
            loaded.sessions[i].webOptions?.automaticSearch = false
        }
        var interrupted = false
        for i in loaded.sessions.indices where !loaded.sessions[i].isUnreadable {
            for j in (loaded.sessions[i].knowledgeReranks ?? []).indices where loaded.sessions[i].knowledgeReranks?[j].status == .running {
                loaded.sessions[i].knowledgeReranks?[j].status = .interrupted
                loaded.sessions[i].knowledgeReranks?[j].issue = "上次重排中断；不会自动重复推理。"; loaded.sessions[i].knowledgeReranks?[j].issueCode = "chat.error.rerankInterrupted"; interrupted = true
            }

            for j in (loaded.sessions[i].assistanceExecutions ?? []).indices {
                let old = loaded.sessions[i].assistanceExecutions![j].record
                if [.pending, .running].contains(old.status) {
                    loaded.sessions[i].assistanceExecutions![j].record = try Self.endingAssistance(old, status: .failed, endedAt: recoveryTime,
                        issue: "上次辅助任务中断；不会自动重跑。", issueCode: "chat.error.assistanceInterrupted")
                    interrupted = true
                }
            }
            for j in (loaded.sessions[i].toolActivities ?? []).indices where loaded.sessions[i].toolActivities?[j].status == .running {
                loaded.sessions[i].toolActivities?[j].status = .interrupted
                loaded.sessions[i].toolActivities?[j].issue = "上次工具操作中断；不会自动重做。"; loaded.sessions[i].toolActivities?[j].issueCode = "chat.error.toolInterrupted"
                interrupted = true
            }
            for j in loaded.sessions[i].attempts.indices where [.running, .saving].contains(loaded.sessions[i].attempts[j].status) {
                loaded.sessions[i].attempts[j].status = .interrupted
                loaded.sessions[i].attempts[j].issue = "上次运行中断；已保留部分文字，不会自动重跑。"; loaded.sessions[i].attempts[j].issueCode = "chat.error.runInterrupted"
                interrupted = true
            }
        }
        return interrupted
    }
}
