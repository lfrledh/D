import Foundation
import DInference

extension ChatController {
    public var mediaWorkspaceAvailable: Bool { !isTemporary || mediaPolicy.hasPrivateWorkspace }
    /// Caller must present an explicit save confirmation. Only the selected bytes
    /// go to the destination, never the tool request, lineage or conversation.
    public func retainTemporaryMedia(_ ref: WorkflowAssetReference, in destination: ProjectStore,
                                    admittedActivity token: UUID) async throws -> WorkflowAssetReference {
        func check() throws {
            guard isTemporary, mediaWorkspaceAvailable, isLoaded,
                  store !== destination, hasExternalActivity(token),
                  let session = selectedSession, session.toolActivities?.contains(where: { activity in
                      guard case .generate(let job) = activity.request, activity.output == ref,
                            activity.status == .completed else { return false }
                      return selectedPath.contains { $0.attemptID == job.sourceAttemptID }
                  }) == true else { throw DIssue(code: "chat.error.invalidToolRecord") }
        }
        try check()
        let (bytes, type) = try await store.temporaryMedia(ref)
        try Task.checkCancellation()
        try check()
        return try await destination.acceptPrivateResult(bytes, type: type,
            name: creationText("chat.creation.retainedTemporaryResult", "Temporary chat · selected result"),
            digest: ref.sha256)
    }

    /// Declining still checks the saved proposal and current leaf, but needs no live installation.
    func declinableProposal(_ id: UUID, sessionID: UUID) async throws -> ChatMediaGeneration? {
        try await checkedMediaProposal(id, sessionID: sessionID, provider: nil)?.job
    }

    private func checkedMediaProposal(_ id: UUID, sessionID: UUID,
        provider: (@MainActor (UUID) async -> [ChatMediaOffer])?) async throws
        -> (job: ChatMediaGeneration, offered: [ChatMediaOffer], current: [ChatMediaOffer])? {
        try requireLoaded()
        let owner = state.sessions[try index(sessionID)]
        let epoch = mediaPolicy.epoch
        guard mediaPolicy.enabled, mediaWorkspaceAvailable, !isBusy, !isDiscarding, allowsSubmission(), pendingSaveAttemptID == nil,
              state.selectedSessionID == sessionID, !owner.archived, owner.contextChoices?.deletedAt == nil,
              let source = owner.attempts.last(where: { $0.id == id }),
              !hasUnsavedResult(id), source.sessionID == sessionID, source.assistantMessageID == owner.selectedLeafID,
              owner.messages.contains(where: { $0.id == source.assistantMessageID && $0.role == .assistant &&
                $0.attemptID == id && $0.parentID == source.userMessageID && $0.importedSource == nil }),
              let offer = source.savedMediaProposal, let ref = source.output,
              ref.projectID == projectIdentity,
              !(owner.toolActivities ?? []).contains(where: { activity in
                  if case .generate(let request) = activity.request { return request.sourceAttemptID == id }
                  return false
              }) else { return nil }
        let content = try await store.workflowLanguageContent(ref)
        guard content.end == source.languageEnd, content.response == source.response,
              content.rawText.utf8.elementsEqual(source.rawText.utf8),
              let record = try await store.assetMetadataSnapshot(id: ref.assetID, reference: ref).record,
              record.reference == ref, record.stepID == id,
                  record.operationID == source.validationNode.operationID, record.storedRequest?.header.id == id else { return nil }
        let current: [ChatMediaOffer]
        if let provider { current = await provider(sessionID) }
        else { current = [] }
        try Task.checkCancellation()
        try requireLoaded()
        let active = state.sessions[try index(sessionID)]
        guard allowsSubmission(), !isBusy, !isDiscarding, pendingSaveAttemptID == nil,
              state.selectedSessionID == sessionID, !active.archived, active.contextChoices == owner.contextChoices,
              active.selectedLeafID == owner.selectedLeafID, !hasUnsavedResult(id),
              active.attempts.last(where: { $0.id == id }) == source, active.toolActivities == owner.toolActivities,
              mediaPolicy.enabled, mediaPolicy.epoch == epoch else { return nil }
        return (offer, source.mediaOffers ?? [], current)
    }

    /// Re-evaluate the published response and installation, never execute a decoded record.
    public func mediaReview(_ id: UUID, sessionID: UUID, forDisplay: Bool = false) async throws -> ChatMediaReview? {
        guard let provider = mediaOfferProvider,
              let (offer, offered, current) = try await checkedMediaProposal(
                id, sessionID: sessionID, provider: provider) else { return nil }
        // Display can still offer dismissal. Never silently choose a different installation.
        guard current.contains(offer.offer) else {
            return forDisplay ? .init(sessionID: sessionID, job: offer, options: []) : nil
        }
        let models = ModelCatalog.publicInventory
        let options = offered.compactMap { media -> ChatMediaReview.Option? in
            guard media.task == offer.offer.task, media.reference == offer.offer.reference,
                  current.contains(media),
                  let entry = models.first(where: { $0.workflowIdentity == media.identity &&
                      $0.workflowProfileID == media.operationID }) else { return nil }
            return .init(offer: media, title: entry.displayTitle)
        }
        guard options.contains(where: { $0.offer == offer.offer }) else { return nil }
        return .init(sessionID: sessionID, job: offer, options: options)
    }
}

extension ChatController {
    func addingMediaTools(to input: WorkflowNode, sessionID: UUID, inputs: [String: WorkflowValue],
                          submitted: WorkflowServices.ModelResolver?) async throws -> (WorkflowNode, [ChatMediaOffer]?, TextTemplatePreview?) {
        var node = input
        var additions: [ChatMediaOffer]?
        var checked: TextTemplatePreview?
        if mediaPolicy.enabled, mediaWorkspaceAvailable, node.parameters["outputMode"] == .text("response"), let provider = mediaOfferProvider {
            let capacity = ChatMediaOffer.capacity(for: node)
            if capacity > 0 {
                let prior = state.sessions[try index(sessionID)]
                let selected = state.selectedSessionID
                let epoch = mediaPolicy.epoch
                let available = await provider(sessionID)
                guard epoch == mediaPolicy.epoch, mediaPolicy.enabled else { return (input, nil, nil) }
                try Task.checkCancellation()
                try requireLoaded()
                guard state.selectedSessionID == selected, state.sessions[try index(sessionID)] == prior else {
                    throw DIssue(code: "chat.error.sessionChangedBeforeRun")
                }
                let raw = node.parameters["toolsJSON"]?.string ?? ""
                // Don't replace custom tools or invalidate a request when additions don't fit.
                _ = try WorkflowLanguageMessageForm.tools(raw)
                if let (json, offered) = try? ChatMediaOffer.merge(available, into: raw, capacity: capacity),
                   !offered.isEmpty {
                    var enriched = node
                    enriched.parameters["toolsJSON"] = .text(json)
                    if (try? WorkflowRegistry.standard.validate(enriched)) != nil {
                        // Automatic additions must not crowd out a user's tools or text. Media placeholders
                        // are only a lower bound; the backend still checks the actual expanded prompt.
                        if WorkflowModelRoutes.supportsTemplatePreview(node.operationID) {
                            let service = try makeServices()
                            let preview = try? await service.previewLanguageTemplate(
                                node: enriched, inputs: inputs, submitted: submitted)
                            try Task.checkCancellation()
                            try requireLoaded()
                            guard state.selectedSessionID == selected, state.sessions[try index(sessionID)] == prior else {
                                throw DIssue(code: "chat.error.sessionChangedBeforeRun")
                            }
                            guard mediaPolicy.enabled, mediaPolicy.epoch == epoch,
                                  let preview, !preview.templateTokenIDs.isEmpty,
                                  let limit = node.parameters["maximumPromptTokens"]?.integer,
                                  preview.templateTokenIDs.count <= limit else { return (input, nil, nil) }
                            checked = preview
                        }
                        node = enriched
                        additions = offered
                    }
                }
            }
        }
        return (node, additions, checked)
    }
}

extension ChatController {
    public func runFeedback(for attempt: ChatAttempt) async throws -> ChatRunFeedback {
        guard let reference = attempt.output else { return .init(metadata: [:]) }
        let archive = try await store.workflowState().archive
        guard let record = archive?.assets.first(where: { $0.reference == reference }) else {
            throw DIssue("Measured output metadata is unavailable.", code: "chat.error.outputMetadata")
        }
        return .init(metadata: record.metadata)
    }

    func runApprovedMedia(_ job: ChatMediaGeneration, sessionID: UUID, id: UUID) async throws {
        try requireLoaded()
        let owner = state.sessions[try index(sessionID)]
        let registry = WorkflowRegistry.standard, offer = job.effectiveOffer
        guard mediaPolicy.enabled, mediaWorkspaceAvailable, mediaPolicy.permitsOutput(offer.task),
              state.selectedSessionID == sessionID, activeToolSessionID == sessionID, mediaRunID == id,
              owner.attempts.first(where: { $0.id == job.sourceAttemptID })?.assistantMessageID == owner.selectedLeafID,
              owner.toolActivities?.last?.id == id, owner.toolActivities?.last?.status == .running,
              owner.toolActivities?.last?.request == .generate(job),
              let definition = registry.operation(offer.operationID)?.definition,
              job.parameters.isEmpty, job.references == (offer.reference.map { [$0] } ?? []) else { throw DIssue(code: "chat.error.invalidToolRecord") }
        var node = definition.makeNode()
        registry.setInitialModel(offer.identity, on: &node)
        if definition.usesImageCandidates { node.parameters["count"] = .integer(1) }
        let port = ChatMediaOffer.inputPort(offer.task)
        var inputs: [String: WorkflowValue] = [port: .data(.text(job.effectivePrompt))]
        if let reference = offer.reference {
            let prefix = "edit_previous_image_"
            let originalChoice = ChatMediaOffer(task: offer.task, operationID: offer.operationID,
                identity: offer.identity, installation: offer.installation, function: String(offer.function.dropFirst(prefix.count)))
            guard offer.function.hasPrefix(prefix), includingPreviousImage([originalChoice], sessionID: sessionID).contains(offer) else {
                throw DIssue(code: "chat.error.invalidToolRecord")
            }
            inputs[definition.usesImageCandidates ? "ref" : "references"] = .asset(reference)
        }
        let call = WorkflowExecutionContext(node: node, stepID: id, inputs: inputs)
        try registry.validateInputs(inputs, node: node, connectedPorts: Set(inputs.keys))
        let service = try makeServices()
        guard service.store === store else { throw DIssue(code: "chat.error.sessionChangedBeforeRun") }
        bindMediaProgress(service, id: id)
        try service.beginQuickPlan(node: node, installationID: offer.installation.rawValue, originals: [])
        defer { service.clearPlanBindings() }
        try Task.checkCancellation()
        do {
            let result = try await withTaskCancellationHandler {
                try await service.executeCall(call)
            } onCancel: { Task { @MainActor in await service.cancel() } }
            guard case .outputs(let values) = result else { throw DIssue(code: "chat.error.invalidToolRecord") }
            try finishMedia(values, owner: sessionID, id: id)
        } catch {
            if service.hasPendingPublication(stepID: id) {
                retainMedia(service, owner: sessionID, call: call)
            }
            throw error
        }
        try await flush()
    }

    func finishMedia(_ values: [String: WorkflowValue], owner: UUID, id: UUID) throws {
        let si = try index(owner)
        guard let ai = state.sessions[si].toolActivities?.firstIndex(where: { $0.id == id }),
              var row = state.sessions[si].toolActivities?[ai], row.output == nil,
              case .generate(let job) = row.request, let output = values["output"] else {
            throw DIssue(code: "chat.error.missingToolRecord")
        }
        let ref: WorkflowAssetReference
        row.issue = nil; row.issueCode = nil; row.issueArguments = nil
        if case .collection(let items) = output, items.count == 1, let item = items.first {
            guard let asset = item.asset else {
                throw DIssue(item.error ?? "", code: item.errorCode ?? "chat.error.invalidToolRecord",
                             arguments: item.errorArguments ?? [:])
            }
            ref = asset
            if let error = item.error {
                row.issue = error; row.issueCode = item.errorCode; row.issueArguments = item.errorArguments
                row.status = .failed
            }
        } else if let asset = output.asset { ref = asset }
        else { throw DIssue(code: "chat.error.invalidToolRecord") }
        guard ref.projectID == projectIdentity, ref.kind == job.kind else { throw DIssue(code: "chat.error.invalidToolRecord") }
        if row.issue == nil {
            row.status = .completed; row.issueCode = nil; row.issueArguments = nil
        }
        row.output = ref
        row.endedAt = Date()
        try row.validate()
        state.sessions[si].toolActivities?[ai] = row
        changed()
    }
}

public struct ChatMediaReview: Sendable, Equatable {
    public struct Option: Sendable, Identifiable, Equatable {
        let offer: ChatMediaOffer
        public let title: String
        public var id: String { offer.function }
    }

    public let sessionID: UUID
    public let job: ChatMediaGeneration
    public let options: [Option]
    public var selectedID: String { job.offer.function }
    public var type: EngineTask { job.offer.task }
}

extension ChatAttempt {
    public var proposedMediaGeneration: Bool {
        savedMediaProposal != nil
    }
}

extension ChatController {
    func mediaProposal(_ id: UUID, sessionID: UUID) async throws -> ChatMediaGeneration? {
        try await mediaReview(id, sessionID: sessionID)?.job
    }

    func includingPreviousImage(_ choices: [ChatMediaOffer], sessionID: UUID) -> [ChatMediaOffer] {
        guard let session = selectedSession, session.id == sessionID,
              let activities = session.toolActivities, !activities.isEmpty else { return choices }
        let excluded = Set(session.contextChoices?.excludedMessageIDs ?? [])
        let prior = selectedPath.reversed().lazy.compactMap { message -> (ChatMediaGeneration, WorkflowAssetReference)? in
            guard message.role == .assistant, let attempt = message.attemptID, !excluded.contains(message.id),
                  let row = activities.last(where: {
                      if case .generate(let job) = $0.request { return job.sourceAttemptID == attempt }
                      return false
                  }), row.status == .completed, case .generate(let old) = row.request,
                  let image = row.output, image.kind == .image, image.projectID == self.projectIdentity else { return nil }
            return (old, image)
        }.first
        guard let (_, image) = prior else { return choices }
        let registry = WorkflowRegistry.standard
        let editing = choices.compactMap { item -> ChatMediaOffer? in
            guard item.task == .image, item.reference == nil,
                  let definition = registry.operation(item.operationID)?.definition else { return nil }
            let port = definition.usesImageCandidates ? "ref" : "references"
            guard definition.inputs.contains(where: { $0.id == port && $0.kinds.contains(.image) }) else { return nil }
            var n = definition.makeNode()
            registry.setInitialModel(item.identity, on: &n)
            let inputs: [String: WorkflowValue] = ["prompt": .data(.text("x")), port: .asset(image)]
            do {
                try registry.validateInputs(inputs, node: n, connectedPorts: Set(inputs.keys))
            } catch { return nil }
            return .init(task: .image, operationID: item.operationID, identity: item.identity,
                         installation: item.installation, function: "edit_previous_image_" + item.function,
                         reference: image)
        }
        return choices + editing
    }
}
