import Foundation
import DInference

/// The model may propose a prompt. It never chooses a path, installation or execution settings.
struct ChatMediaOffer: Codable, Sendable, Equatable {
    let task: EngineTask
    let operationID: String
    let identity: String
    let installation: ModelID
    let function: String
    var reference: WorkflowAssetReference? = nil

    static func inputPort(_ task: EngineTask) -> String {
        task == .speech ? "text" : "prompt"
    }

    var definition: TextToolDefinition {
        .init(name: function, description: reference == nil
              ? "Suggest \(task.rawValue) for the user to review."
              : "Edit the previous image. Provide a complete updated prompt.",
              parameters: ["type": .string("object"),
                           "properties": .object(["prompt": .object(["type": .string("string")])]),
                           "required": .array([.string("prompt")]), "additionalProperties": .bool(false)])
    }
}

/// A saved request is a receipt, never permission to run on reopen.
public struct ChatMediaGeneration: Codable, Sendable, Equatable {
    let offer: ChatMediaOffer
    public let sourceAttemptID: UUID
    public let callID: String
    public let prompt: String
    public let references: [WorkflowAssetReference]
    public let parameters: [String: WorkflowScalar]

    struct Approval: Codable, Sendable, Equatable {
        let offer: ChatMediaOffer
        let prompt: String?
    }
    private(set) var approved: Approval? = nil
    var effectiveOffer: ChatMediaOffer { approved?.offer ?? offer }
    public var effectivePrompt: String { approved?.prompt ?? prompt }
    var original: Self {
        var value = self
        value.approved = nil
        return value
    }

    func approving(_ choice: ChatMediaOffer, text: String, frozen: [ChatMediaOffer], current: [ChatMediaOffer]) throws -> Self {
        guard approved == nil, choice.task == offer.task, choice.reference == offer.reference,
              frozen.contains(choice), current.contains(choice), current.contains(offer) else {
            throw DIssue(code: "chat.error.invalidToolRecord")
        }
        var value = self
        if !text.utf8.elementsEqual(prompt.utf8) || choice != offer {
            value.approved = .init(offer: choice, prompt: text.utf8.elementsEqual(prompt.utf8) ? nil : text)
        }
        try value.validate()
        guard try JSONEncoder().encode(ChatToolRequest.generate(value)).count <= 65_536 else {
            throw DIssue(code: "chat.error.invalidToolRecord")
        }
        return value
    }

    var kind: WorkflowDataKind? {
        switch offer.task {
        case .image: .image
        case .video: .video
        case .music, .speech: .audio
        default: nil
        }
    }

    private static func token(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 45
        }
    }

    static func validDigest(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func validate() throws {
        guard kind != nil, !offer.operationID.isEmpty, !offer.identity.isEmpty,
              Self.token(offer.function), Self.token(callID),
              effectiveOffer.task == offer.task, effectiveOffer.reference == offer.reference,
              !effectivePrompt.contains("\0"), !effectivePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              offer.reference.map({ references == [$0] && $0.kind == .image && offer.task == .image }) ?? true,
              !prompt.contains("\0"), !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              Set(references.map(\.projectID)).count <= 1,
              Set(references.map(\.assetID)).count == references.count,
              references.allSatisfy({ [.image, .video, .audio].contains($0.kind) && Self.validDigest($0.sha256) }),
              parameters.allSatisfy({ Self.token($0.key) && $0.value.decimal?.isFinite != false &&
                    !["modelID","installationID","directory","path","outputDirectory","toolsJSON",
                      "messagesJSON","command","prompt","promptText"].contains($0.key) })
        else { throw DIssue(code: "chat.error.invalidToolRecord") }
    }

    static func proposal(from response: TextResponse, attempt: UUID,
                         offers: [ChatMediaOffer], current: [ChatMediaOffer],
                         references: [WorkflowAssetReference], parameters: [String: WorkflowScalar]) -> Self? {
        guard response.finishReason == .toolCalls, response.toolCalls.count == 1,
              let call = response.toolCalls.first, call.validationError == nil,
              call.arguments.count == 1, case .string(let text)? = call.arguments["prompt"] else { return nil }
        let matches = offers.filter { $0.function == call.name }
        guard matches.count == 1, let match = matches.first, current.contains(match) else { return nil }
        let request = Self(offer: match, sourceAttemptID: attempt, callID: call.id,
                           prompt: text, references: match.reference.map { [$0] } ?? references, parameters: parameters)
        guard (try? request.validate()) != nil,
              let bytes = try? JSONEncoder().encode(ChatToolRequest.generate(request)), bytes.count <= 65_536
        else { return nil }
        return request
    }
}

extension ChatAttempt {
    func validateMediaOffers() throws {
        guard let offers = mediaOffers else { return }
        let raw = validationNode.parameters["toolsJSON"]?.string ?? ""
        guard !offers.isEmpty, Set(offers.map(\.function)).count == offers.count,
              let tools = try WorkflowLanguageMessageForm.tools(raw),
              Set(tools.map(\.name)).count == tools.count,
              offers.allSatisfy({ tools.contains($0.definition) })
        else { throw DIssue(code: "chat.error.invalidToolRecord") }
    }
}

extension ChatMediaGeneration {
    /// Receipts must belong to a frozen structured call in this session.
    /// Reading old work never requires a currently installed model.
    static func validateHistory(_ activities: [ChatToolActivity], in session: ChatSession) throws {
        let media = activities.compactMap { record -> (Self, WorkflowAssetReference?)? in
            if case .generate(let job) = record.request { return (job, record.output) }
            return nil
        }
        guard !media.isEmpty else { return }
        let relevant = Set(media.map { $0.0.sourceAttemptID })
        let attempts = session.attempts.filter { relevant.contains($0.id) }
        guard relevant.count == media.count, attempts.count == relevant.count,
              Set(attempts.map(\.id)) == relevant else { throw DIssue(code: "chat.error.invalidToolRecord") }
        let indexed = Dictionary(uniqueKeysWithValues: attempts.map { ($0.id, $0) })
        for (job, published) in media {
            guard let original = indexed[job.sourceAttemptID],
                  original.sessionID == session.id,
                  let proposed = original.savedMediaProposal, proposed.offer == job.offer,
                  original.mediaOffers?.contains(job.effectiveOffer) == true,
                  proposed.references == job.references, proposed.parameters == job.parameters,
                  proposed.callID == job.callID, proposed.prompt.utf8.elementsEqual(job.prompt.utf8),
                  let text = original.output, published == nil || published?.projectID == text.projectID,
                  job.references.allSatisfy({ $0.projectID == text.projectID })
            else { throw DIssue(code: "chat.error.invalidToolRecord") }
        }
    }
}

extension ChatMediaOffer {
    @MainActor static func capacity(for node: WorkflowNode) -> Int {
        guard let id = node.parameters["modelID"]?.string, !id.isEmpty,
              WorkflowModelRoutes.admitsNewChat(node.operationID),
              WorkflowModelRoutes.permitsSelection(operationID: node.operationID, modelID: id),
              WorkflowRegistry.standard.operation(node.operationID)?.definition.fields.contains(where: { $0.id == "toolsJSON" }) == true
        else { return 0 }
        let entries = ModelCatalog.publicInventory.filter { $0.workflowIdentity == id && $0.workflowProfileID == node.operationID }
        guard entries.count == 1, let spec = entries[0].availableDeclaration,
              let task = spec.tasks.first(where: { $0.task == .text }),
              task.inputs["messages"] != nil, let tools = task.inputs["tools"],
              task.output["toolCalls"] == .bool(true),
              !task.activeRules(for: node).contains(where: { $0.forbid?.contains("tools") == true })
        else { return 0 }
        return tools.maximum ?? 1
    }

    /// Refresh candidates can include an unplugged drive. Returning a file ID here
    /// never advertises a tool or grants permission to run.
    @MainActor static func refreshIDs(in snapshot: ModelLibrarySnapshot) -> Set<ModelID> {
        let catalogs = Set(snapshot.catalog.filter { entry in
            guard let declaration = entry.availableDeclaration, declaration.commandOnly != true else { return false }
            return declaration.tasks.contains {
                [.image, .video, .music, .speech].contains($0.task) && $0.inputs[inputPort($0.task)] != nil
            }
        }.map(\.id))
        return Set(snapshot.resources.compactMap { resource in
            let record = resource.record
            guard catalogs.contains(record.catalogID), record.registrationState == .registered,
                  record.state == .installed, resource.control.fileState == .verified else { return nil }
            return record.id
        })
    }

    /// Do not replace a known eligible offer with the sibling that happened
    /// to come online during validation. A missing first offer can recover only
    /// through the same installation and unchanged explicit selection.
    func rechecked(from initial: ModelLibrarySnapshot, prior: [Self],
                   preference: ModelID?, current: ModelID?) -> Bool {
        guard preference == current, current == nil || current == installation else { return false }
        if let known = prior.first(where: { $0.identity == identity }) {
            return self == known
        }
        return initial.resources.contains {
            $0.record.id == installation && $0.record.availability != .available
        }
    }

    @MainActor static func available(in snapshot: ModelLibrarySnapshot,
        selection: (String, WorkflowModelKind) throws -> WorkflowModelBookmarks.Source?
    ) -> [Self] {
        var result: [Self] = []
        let registry = WorkflowRegistry.standard
        for (index, entry) in snapshot.catalog.enumerated() {
            guard let id = entry.workflowIdentity, let op = entry.workflowProfileID,
                  let spec = entry.availableDeclaration, spec.commandOnly != true,
                  let def = registry.operation(op)?.definition, let kind = def.modelKind,
                  WorkflowModelRoutes.permitsSelection(operationID: op, modelID: id),
                  let schema = spec.tasks.first(where: {
                      [.image, .video, .music, .speech].contains($0.task) &&
                      WorkflowModelKind(engineTask: $0.task) == kind && $0.inputs[inputPort($0.task)] != nil
                  }) else { continue }
            let port = inputPort(schema.task)
            guard def.inputs.contains(where: { $0.id == port && $0.kinds.contains(.text) }) else { continue }
            let candidates = snapshot.runnableResources(identity: id)
            guard !candidates.isEmpty else { continue }
            let file: ModelID
            do {
                switch try selection(id, kind) {
                case .selected(let chosen): file = chosen
                case nil where candidates.count == 1: file = candidates[0].record.id
                default: continue
                }
                guard candidates.contains(where: { $0.record.id == file && $0.record.catalogID == entry.id }) else { continue }
                var n = def.makeNode()
                registry.setInitialModel(id, on: &n)
                try registry.validateInputs([port: .data(.text("x"))], node: n, connectedPorts: [port])
            } catch { continue }
            let medium = schema.task.rawValue.split(separator: ".")[0]
            let key = "propose_\(medium)_\(index + 1)"
            result.append(.init(task: schema.task, operationID: op, identity: id, installation: file, function: key))
        }
        return result
    }

    /// Existing custom tool bytes stay unchanged. Never take over a user's function name.
    static func merge(_ offers: [Self], into raw: String, capacity: Int) throws -> (String, [Self]) {
        guard capacity > 0, !offers.isEmpty else { return (raw, []) }
        let existing = try WorkflowLanguageMessageForm.tools(raw)
        guard existing?.isEmpty != true else { return (raw, []) }
        let saved = existing ?? []
        let names = Set(saved.map(\.name))
        let accepted = offers.filter { !names.contains($0.function) }
        guard !accepted.isEmpty, saved.count + accepted.count <= capacity,
              Set(accepted.map(\.function)).count == accepted.count else { return (raw, []) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let suffix = String(decoding: try encoder.encode(accepted.map(\.definition)), as: UTF8.self)
        let merged: String
        if saved.isEmpty { merged = suffix }
        else if let end = raw.lastIndex(of: "]") {
            merged = String(raw[..<end]) + "," + String(suffix.dropFirst()) + String(raw[raw.index(after: end)...])
        } else { throw DIssue(code: "chat.error.invalidAnswerSettings") }
        guard let checked = try WorkflowLanguageMessageForm.tools(merged),
              checked == saved + accepted.map(\.definition) else { throw DIssue(code: "chat.error.invalidAnswerSettings") }
        try TextRequest(prompt: "", tools: checked).validateConversation()
        return (merged, accepted)
    }
}

extension ChatAttempt {
    var savedMediaProposal: ChatMediaGeneration? {
        guard status == .partial, languageEnd?.cause == .completed,
              output?.kind == .text, let record = executionRecords?.last,
              record.requestID == id, record.state == .completed, record.executionStarted == true,
              let response, response.finishReason == .toolCalls,
              let offers = mediaOffers, !offers.isEmpty, (try? validateMediaOffers()) != nil else { return nil }
        return ChatMediaGeneration.proposal(from: response, attempt: id, offers: offers,
                         current: offers, references: [], parameters: [:])
    }
}
