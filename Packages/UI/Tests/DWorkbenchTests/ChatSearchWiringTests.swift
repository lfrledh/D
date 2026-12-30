import DTestSupport
import DInference
import DMedia
import Foundation
import Testing
@testable import DWorkbench

private actor SearchWiringTransport: ChatWebTransport {
    nonisolated let entered: AsyncStream<URLRequest>
    private let signal: AsyncStream<URLRequest>.Continuation
    private var calls: [URLRequest] = []
    private let searchBody: String?
    private let waits: Bool
    private let failure: Failure?
    enum Failure: Sendable { case searchHTTP, pageHTTP, timeout }
    init(waits: Bool = false, searchBody: String? = nil, failure: Failure? = nil) {
        self.failure = failure
        self.searchBody = searchBody
        (entered, signal) = AsyncStream.makeStream()
        self.waits = waits
    }
    func requests() -> [URLRequest] { calls }
    func send(_ request: URLRequest, maximumBytes: Int) async throws -> ChatWebHTTPResponse {
        calls.append(request); signal.yield(request)
        if waits { try await waitForTestCancellation(within: .seconds(30)) }
        let search = request.url?.host == "api.search.brave.com"
        if failure == .timeout { throw URLError(.timedOut) }
        if (search && failure == .searchHTTP) || (!search && failure == .pageHTTP) {
            return .init(statusCode: 503, mimeType: "text/plain", url: request.url, body: Data("not source text".utf8))
        }
        let body = search
            ? (searchBody ?? #"{"web":{"results":[{"title":"Search title","url":"https://example.com/source","description":"TRANSIENT_SNIPPET_CANARY"}]}}"#)
            : "PAGE_BODY_CANARY: actual independently read text."
        return .init(statusCode: 200, mimeType: search ? "application/json" : "text/plain", url: request.url, body: Data(body.utf8))
    }
}

private actor SearchAnswerEngine: InferenceEngine {
    private(set) var requests: [InferenceRequest] = []
    private var proposal: (ChatMediaOffer, WorkflowFixtureEngine)?
    private var templateCount = 8192
    func previewSize() -> Int { templateCount }
    func switchToPlainText() { proposal = nil; templateCount = 8193 }
    func propose(_ offer: ChatMediaOffer, using images: WorkflowFixtureEngine) {
        proposal = (offer, images)
    }
    private let emitsDelta: Bool
    private let answers: [String]
    init(emitsDelta: Bool = true, answers: [String] = ["Local model answer"]) {
        self.emitsDelta = emitsDelta; self.answers = answers
    }
    func submit(_ request: InferenceRequest, backendID: String) async throws -> InferenceRun {
        let answer = answers[min(requests.count, answers.count - 1)]
        requests.append(request)
        if let (offer, pictures) = proposal {
            if request.input.capability == .imageGeneration {
                return try await pictures.submit(request, backendID: backendID)
            }
            guard case .text(let t) = request.input, t.tools?.contains(offer.definition) == true else {
                throw DIssue("missing frozen tool")
            }
            let response = TextResponse(rawText: "<tool_call>fixture</tool_call>", toolCalls: [
                .init(id: "call_1", name: offer.function, arguments: ["prompt": .string(answer)])
            ], finishReason: .toolCalls)
            var r = InferenceExecutionRecord(request: request,
                backend: .init(id: backendID, version: "fixture", capabilities: [.textGeneration]), budget: 128)
            r.executionStarted = true
            r.state = .completed
            let receipt = r
            return .init(id: request.id, events: AsyncThrowingStream { $0.finish() }, cancel: {},
                         outcome: { .completed(.init(textResponse: response)) }, executionRecord: { receipt })
        }
        return .init(id: request.id, events: AsyncThrowingStream { c in
            if emitsDelta { c.yield(.textDelta(answer)) }; c.finish()
        }, cancel: {}, outcome: {
            .completed(.init(textResponse: .init(rawText: answer, finalText: answer, finishReason: .stop)))
        })
    }
}

private actor SearchCredentialGate {
    nonisolated let entered: AsyncStream<Bool>
    private let signal: AsyncStream<Bool>.Continuation
    private var continuation: CheckedContinuation<String, Never>?
    init() { (entered, signal) = AsyncStream.makeStream() }
    func credential() async -> String {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            signal.yield(true)
        }
    }
    func release() { continuation?.resume(returning: "fixture-secret-canary"); continuation = nil }
}

@Suite("Search provider app wiring", .serialized) @MainActor
struct ChatSearchWiringTests {
    @Test func disablingMediaInAnotherWorkspaceConsumesOutstandingGrants() throws {
        let suite = UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let first = ChatMediaPolicy(), second = ChatMediaPolicy(), cold = ChatMediaPolicy()
        first.configure(settings: settings, temporary: false)
        second.configure(settings: settings, temporary: false)
        let session = UUID(), request = UUID()
        first.setAllowed(true, in: session)
        first.submitted(request, in: session, eligible: true)
        #expect(first.automatic(request, session: session))
        #expect(!second.isAllowed(session))
        let epoch = first.epoch
        second.setEnabled(false)
        #expect(!first.enabled && first.epoch != epoch)
        cold.configure(settings: settings, temporary: false)
        #expect(!cold.enabled)
        cold.setEnabled(true)
        #expect(first.enabled && !first.isAllowed(session))
        #expect(!first.begin(request, session: session, automatic: true))
        let isolated = ChatMediaPolicy()
        isolated.configure(settings: settings, temporary: true)
        isolated.setEnabled(true)
        #expect(!isolated.enabled)
    }

    @Test(arguments: [false, true]) func approvedMedia(_ stop: Bool) async throws {
        let (root, store, pictures, owner) = try await WorkflowLifecycleTests().fixture()
        let catalog = try ModelCatalog.entries()
        let tx = try #require(catalog.first { $0.id == "qwen35-9b-q4" })
        let im = try #require(catalog.first { $0.id == "flux2-klein-4b-q8" })
        let spec = try #require(im.availableDeclaration)
        let tid = try #require(tx.workflowIdentity)
        let offer = ChatMediaOffer(task: .image, operationID: try #require(im.workflowProfileID),
            identity: try #require(im.workflowIdentity), installation: ModelID(), function: "propose_image")
        let engine = SearchAnswerEngine(answers: ["snow cat"])
        await pictures.enableExecutionRecords()
        await engine.propose(offer, using: pictures)
        let runtime = WorkbenchSession(engine: engine, backendID: spec.engine.id, status: {
            .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
        }, shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text",
            previewTextTemplate: { _, _ in
                .init(sourceTemplate: "template", renderedTemplate: "test",
                      templateTokenIDs: Array(repeating: 1, count: await engine.previewSize()), diagnostics: [])
            }, imageCapability: .scalableKlein4B)
        // Match ProjectSession.makeChatController: keep the execution owner but
        // give each preview and run a fresh operation-local cancellation state.
        @MainActor final class PublicationProbe {
            var checkpoint: (@Sendable (WorkflowStoreCheckpoint) throws -> Void)?
            var latest: WorkflowServices?
        }
        let publication = PublicationProbe()
        let chat = ChatController(store: store) {
            let service = WorkflowServices(store: store, session: runtime,
                installationBookmark: { $0 == offer.identity ? offer.installation : nil }) { kind, key in
                guard kind == .image, key == offer.identity else { throw DIssue("capture bypassed") }
                return .init(identity: key, reference: .init(directory: root, revision: spec.executionRevision,
                    installationID: offer.installation.rawValue), backendID: spec.engine.id,
                    installationID: offer.installation, operationID: offer.operationID,
                    imageRecipe: .klein(capability: .scalableKlein4B))
            }
            service.publicationCheckpoint = publication.checkpoint
            publication.latest = service
            return service
        }
        chat.captureModel = { key in
            guard key == tid else { throw DIssue("wrong identity") }
            return { _, id in
                .init(identity: id, reference: .init(directory: root, revision: tx.revision),
                    backendID: "fixture.text", operationID: WorkflowModelRoutes.qwen35,
                    textCapability: .init(maximumPromptTokens: 8192, maximumOutputTokens: 1024,
                                         profile: TextExecutionCapability.qwen35VLMProfile))
            }
        }
        chat.mediaOfferProvider = { _ in [offer] }
        await chat.load()
        let id = try chat.newSession()
        var node = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        node.parameters["modelID"] = .text(tid)
        node.parameters["outputMode"] = .text("response")
        node.parameters["maximumPromptTokens"] = .integer(8192)
        node.parameters["maximumOutputTokens"] = .integer(256)
        try chat.updateConfiguration(node, sessionID: id)
        let ref = try await store.importWorkflowPNG(workflowFixturePNG(width: 256, height: 256), name: "cat").record.reference
        _ = try await chat.addAttachment(ref, name: "cat", sessionID: id)
        try chat.updateDraft("画一只雪地里的橘猫", sessionID: id)
        try await chat.send(sessionID: id)
        await chat.waitForCompletion()
        guard case .text(let input)? = await engine.requests.first?.input else { throw DIssue("no text request") }
        #expect(input.allImages.count == 1)
        let a = try #require(chat.selectedSession?.attempts.last)
        #expect(a.mediaOffers == [offer] && a.status == .partial && a.languageEnd?.cause == .completed)
        let job = try #require(try await chat.mediaProposal(a.id, sessionID: id))
        #expect(job.prompt == "snow cat" && job.references.isEmpty)
        let review = try #require(try await chat.mediaReview(a.id, sessionID: id))
        #expect(review.options.first?.title == spec.display.name)
        await #expect(throws: DIssue.self) { try await chat.executeTool(.generate(job), sessionID: id) }
        var release: CheckedContinuation<Void, Never>?
        chat.mediaOfferProvider = { _ in
            guard !Task.isCancelled else { return [] }
            await withCheckedContinuation { release = $0 }
            return [offer]
        }
        let parent = Task { try await chat.confirmMedia(job, sessionID: id) }
        let deadline = ContinuousClock.now + .seconds(5)
        while release == nil, ContinuousClock.now < deadline { await Task.yield() }
        #expect(release != nil)
        parent.cancel()
        release?.resume()
        await #expect(throws: CancellationError.self) { _ = try await parent.value }
        #expect(chat.selectedSession?.toolActivities?.isEmpty != false)
        #expect(await pictures.requests.isEmpty)
        let replacement = ChatMediaOffer(task: offer.task, operationID: offer.operationID,
            identity: offer.identity, installation: ModelID(), function: offer.function)
        chat.mediaOfferProvider = { _ in [replacement] }
        await #expect(throws: DIssue.self) { try await chat.confirmMedia(job, sessionID: id) }
        chat.mediaOfferProvider = { _ in [offer] }
        #expect(await pictures.requests.isEmpty)
        if stop {
            await pictures.configure(action: { try await waitForTestCancellation(within: .seconds(30)) })
            let privateEdit = "edited only for the cancelled image"
            let run = Task { try await chat.confirmMedia(job, sessionID: id, prompt: privateEdit) }
            try await waitForTestState(.seconds(10)) { await pictures.requests.count == 1 }
            let current = try #require(chat.stopRequestID)
            #expect(chat.mediaRunID == current && chat.activeToolSessionID == id)
            #expect(!chat.requestStop(for: UUID()))
            #expect(chat.requestStop(for: current))
            #expect(!chat.requestStop(for: current))
            // A second cancel must not make a broken Stop action look successful.
            do {
                try await waitForTestState(.seconds(10)) {
                    chat.mediaRunID == nil && chat.stopRequestID == nil && !chat.isCancelling
                }
            } catch {
                await chat.cancelTool()
                _ = await run.result
                throw error
            }
            _ = await run.result
            #expect(chat.mediaRunID == nil && chat.stopRequestID == nil && !chat.isCancelling)
            #expect(chat.selectedSession?.toolActivities?.last?.status == .cancelled)
            #expect(chat.selectedSession?.toolActivities?.last?.output == nil)
            let cancelled = await pictures.requests
            let previous = try #require(try cancelled.first?.input.frozenImage())
            #expect(previous.prompt == privateEdit)

            // Ask again on the same branch with tools still on. An edit made on
            // a cancelled card must never become part of the next model input.
            chat.mediaOfferProvider = { [weak chat] target in
                chat?.includingPreviousImage([offer], sessionID: target) ?? []
            }
            try chat.updateDraft("改画一棵树", sessionID: id)
            try await chat.send(sessionID: id)
            await chat.waitForCompletion()
            let following = try #require(chat.selectedSession?.attempts.last)
            #expect(following.id != a.id && following.mediaOffers == [offer])
            guard case .text(let newRequest)? = await engine.requests.last?.input else {
                throw DIssue("missing follow-up")
            }
            #expect(newRequest.messages?.last?.role == .user)
            #expect(newRequest.messages?.last?.parts == [.text("改画一棵树")])
            #expect(!following.messagesJSON.contains(privateEdit))
            #expect(!following.messagesJSON.contains("<tool_call>"))
            let fresh = try #require(try await chat.mediaProposal(following.id, sessionID: id))
            #expect(fresh.references.isEmpty && fresh.sourceAttemptID == following.id)
            try await chat.declineMedia(fresh, sessionID: id)
            #expect(await pictures.requests.count == 1)
        } else {
            publication.checkpoint = { stage in
                if case .assetDurable = stage { throw ProjectStoreError.io("fixture") }
            }
            _ = try? await chat.confirmMedia(job, sessionID: id)
            let before = try #require(chat.selectedSession?.toolActivities?.last)
            let service = try #require(publication.latest)
            try #require(chat.pendingSaveAttemptID == before.id && service.hasPendingSaves)
            publication.checkpoint = nil
            service.publicationCheckpoint = nil
            await chat.retrySave()
            await chat.retrySave()
            let after = try #require(chat.selectedSession?.toolActivities?.last)
            #expect(before.id == after.id && after.status == .completed && after.output?.kind == .image)
            #expect(!service.hasPendingSaves && chat.pendingSaveAttemptID == nil)
        }
        #expect(try await chat.mediaProposal(a.id, sessionID: id) == nil)
        let sent = await pictures.requests
        #expect(sent.count == 1 && sent.first?.model.installationID == offer.installation.rawValue)
        if !stop {
            let result = try #require(chat.selectedSession?.toolActivities?.last?.output)
            chat.mediaOfferProvider = { [weak chat] target in
                chat?.includingPreviousImage([offer], sessionID: target) ?? []
            }
            let edit = try #require(chat.includingPreviousImage([offer], sessionID: id).first { $0.reference == result })
            await engine.propose(edit, using: pictures)
            chat.mediaPolicy.setAllowed(true, in: id)
            try chat.updateDraft("改成夜晚", sessionID: id)
            try await chat.send(sessionID: id)
            await chat.waitForCompletion()
            let next = try #require(chat.selectedSession?.attempts.last)
            let night = try #require(try await chat.mediaProposal(next.id, sessionID: id))
            #expect(night.references == [result])
            #expect(chat.mediaPolicy.automatic(next.id, session: id))
            let other = try chat.newSession()
            try chat.selectSession(id)
            #expect(other != id && !chat.mediaPolicy.automatic(next.id, session: id))
            await #expect(throws: DIssue.self) { try await chat.confirmMedia(night, sessionID: id, automatic: true) }
            try await chat.confirmMedia(night, sessionID: id, prompt: "cat at night")
            let images = await pictures.requests
            try #require(images.count == 2)
            guard case .declared(let call) = images[1].input, call.task == .image else {
                throw DIssue("expected installed image request")
            }
            let edited = try #require(try images[1].input.frozenImage())
            #expect(images[1].model.installationID == offer.installation.rawValue)
            #expect(edited.prompt == "cat at night")
            let data = try await store.workflowData(result)
            let pixels = try ImageReferencePixels.decode(data, mediaType: "image/png", quick: true)
            #expect(pixels.sourceSHA256 == result.sha256)
            #expect(try edited.resolvedReferences().map(\.sha256) == [AssetLocationFiles.hash(pixels.rgb)])
            #expect(chat.selectedSession?.toolActivities?.last?.status == .completed)
            await #expect(throws: DIssue.self) { try await chat.confirmMedia(night, sessionID: id) }
            await engine.propose(offer, using: pictures)
            chat.mediaPolicy.setAllowed(false, in: id)
            try chat.updateDraft("another cat", sessionID: id)
            try await chat.send(sessionID: id)
            await chat.waitForCompletion()
            let last = try #require(chat.selectedSession?.attempts.last)
            let skipped = try #require(try await chat.mediaProposal(last.id, sessionID: id))
            chat.mediaOfferProvider = { _ in [] }
            let offline = try #require(try await chat.mediaReview(last.id, sessionID: id, forDisplay: true))
            #expect(offline.options.isEmpty && offline.job == skipped)
            #expect(try await chat.mediaReview(last.id, sessionID: id) == nil)
            await #expect(throws: DIssue.self) { try await chat.confirmMedia(offline.job, sessionID: id) }
            try await chat.declineMedia(offline.job, sessionID: id)
            chat.mediaOfferProvider = { _ in [offer] }
            #expect(chat.selectedSession?.toolActivities?.last?.status == .cancelled)
            await #expect(throws: DIssue.self) { try await chat.confirmMedia(skipped, sessionID: id) }
            #expect(await pictures.requests.count == 2)
        }
        // At 8193 the optional tools no longer fit; preserve the user's ordinary request.
        await engine.switchToPlainText()
        try chat.updateDraft("继续", sessionID: id)
        try await chat.send(sessionID: id)
        await chat.waitForCompletion()
        let final = try #require(chat.selectedSession?.attempts.last)
        #expect(final.status == .completed && final.mediaOffers == nil && final.id != a.id)
        #expect(!final.messagesJSON.contains("<tool_call>"))
        guard case .text(let continued)? = await engine.requests.last?.input else { throw DIssue("missing continuation") }
        #expect(continued.tools?.isEmpty != false)
        #expect(await pictures.requests.count == (stop ? 1 : 2))
        let saved = chat.selectedSession?.toolActivities
        try await chat.prepareForTermination()
        try await owner.close()
        try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let state = try await reopened.chatState()
        #expect(state.sessions.first { $0.id == id }?.toolActivities == saved)
        try await reopened.close()
    }

    @Test func mediaToolsUseDeclaredTextAbilityAndAnUnambiguousVerifiedInstallation() throws {
        let catalog = try ModelCatalog.entries()
        let text = try #require(catalog.first { $0.id == "qwen35-9b-q4" })
        let image = try #require(catalog.first { $0.id == "flux2-klein-4b-q8" })
        let op = try #require(text.workflowProfileID)
        var node = try #require(WorkflowRegistry.standard.operation(op)?.definition.makeNode())
        node.parameters["modelID"] = .text(try #require(text.workflowIdentity))
        #expect(ChatMediaOffer.inputPort(.speech) == "text")
        for task in [EngineTask.image, .video, .music] { #expect(ChatMediaOffer.inputPort(task) == "prompt") }
        let limit = ChatMediaOffer.capacity(for: node)
        try #require(limit > 0)
        node.parameters["modelID"] = .text("text:unregistered")
        #expect(ChatMediaOffer.capacity(for: node) == 0)
        func installed() -> ModelRecord {
            ModelRecord(id: ModelID(), catalogID: image.id, revision: image.revision, storage: .managed,
                state: .installed, availability: .available, downloadedBytes: image.totalBytes,
                totalBytes: image.totalBytes, error: nil, directory: nil, activeLeaseCount: 0)
        }
        let a = installed(), b = installed()
        func snapshotOf(_ records: [ModelRecord]) -> ModelLibrarySnapshot {
            ModelLibrarySnapshot(revision: 1, rootURL: nil, catalog: [image], records: records,
                downloadCredentialConnected: false, copyProgress: nil,
                resources: records.map { .init(record: $0, control: .init(fileState: .verified, origin: .local)) })
        }
        func choices(_ records: [ModelRecord], _ preference: ModelID?) -> [ChatMediaOffer] {
            let snapshot = snapshotOf(records)
            #expect(ChatMediaOffer.refreshIDs(in: snapshot) == Set(records.map(\.id)))
            return ChatMediaOffer.available(in: snapshot) { _, _ in preference.map(WorkflowModelBookmarks.Source.selected) }
        }
        var offline = a
        offline.availability = .unavailable
        #expect(choices([offline], a.id).isEmpty)
        #expect(choices([offline, b], a.id).isEmpty)
        #expect(choices([a], a.id).first?.installation == a.id)
        #expect(choices([], nil).isEmpty)
        #expect(choices([a, b], nil).isEmpty)
        #expect(choices([b], a.id).isEmpty)
        #expect(choices([a, b], b.id).first?.installation == b.id)
        let offer = try #require(choices([a], nil).first)
        #expect(offer.task == .image && offer.installation == a.id)
        let stale = snapshotOf([offline, b])
        #expect(offer.rechecked(from: stale, prior: [], preference: a.id, current: a.id))
        #expect(!offer.rechecked(from: stale, prior: [], preference: b.id, current: a.id))
        #expect(!offer.rechecked(from: stale, prior: choices([b], nil), preference: nil, current: nil))
        #expect(!offer.rechecked(from: snapshotOf([b]), prior: [], preference: nil, current: nil))
        #expect(!offer.rechecked(from: stale, prior: [offer], preference: nil, current: b.id))
        let (frozen, added) = try ChatMediaOffer.merge([offer], into: "", capacity: limit)
        #expect(added == [offer])
        #expect(try WorkflowLanguageMessageForm.tools(frozen) == [offer.definition])
        #expect(try ChatMediaOffer.merge([offer], into: "[]", capacity: limit).1.isEmpty)
        #expect(try ChatMediaOffer.merge([offer], into: frozen, capacity: limit).1.isEmpty)
        let custom = #"[{"name":"keep","parameters":{"type":"object"},"description":"user tool"}]  "#
        #expect(try ChatMediaOffer.merge([offer], into: custom, capacity: 1).0 == custom)
        let merged = try ChatMediaOffer.merge([offer], into: custom, capacity: 2).0
        #expect(merged.hasPrefix(String(custom.dropLast(3)) + ",") && merged.hasSuffix("]  "))

        node.parameters["modelID"] = .text(try #require(text.workflowIdentity))
        node.parameters["toolsJSON"] = .text(merged)
        let raw = #"[{"role":"user","parts":[{"type":"text","text":"q"}]}]"#
        node.parameters["messagesJSON"] = .text(raw)
        let u = ChatMessage(parentID: nil, role: .user, text: "q"), call = UUID()
        let r = ChatMessage(parentID: u.id, role: .assistant, text: "", attemptID: call)
        var session = ChatSession()
        session.messages = [u, r]; session.selectedLeafID = r.id
        var attempt = ChatAttempt(id: call, sessionID: session.id, userMessageID: u.id, assistantMessageID: r.id,
                                  node: node, messagesJSON: raw, inputs: [:], systemPrompt: "")
        attempt.mediaOffers = [offer]
        session.attempts = [attempt]
        var history = ChatState(); history.sessions = [session]
        let inline = try ChatLedger.make(history, inline: true)
        var decoded = try ChatLedger.decode(inline.bytes, in: -1).state
        let restored = try #require(decoded.sessions.first?.attempts.first)
        #expect(restored.mediaOffers == [offer] && restored.messagesJSON == raw)
        #expect(restored.node.parameters["toolsJSON"] == .text(merged))
        let first = try ChatLedger.make(decoded)
        let other = try #require(choices([b], nil).first)
        decoded.sessions[0].attempts[0].mediaOffers = [other]
        try decoded.validate(reusing: first.state)
        let second = try ChatLedger.make(decoded, previous: first)
        #expect(first.pages[0][0].sha != second.pages[0][0].sha)

        let project = UUID()
        let response = TextResponse(rawText: "raw", toolCalls: [
            .init(id: "call_1", name: offer.function, arguments: ["prompt": .string("sunset")])
        ], finishReason: .toolCalls)
        attempt.status = .partial; attempt.response = response; attempt.rawText = response.rawText
        attempt.output = .init(projectID: project, assetID: UUID(), kind: .text, sha256: String(repeating: "a", count: 64))
        let job = try #require(ChatMediaGeneration.proposal(from: response, attempt: call, offers: [offer],
            current: [offer], references: [], parameters: [:]))
        var activity = ChatToolActivity(request: .generate(job))
        activity.status = .completed; activity.endedAt = Date()
        activity.output = .init(projectID: project, assetID: UUID(), kind: .image, sha256: String(repeating: "b", count: 64))
        history.sessions[0].attempts = [attempt]
        history.sessions[0].toolActivities = [activity]
        #expect(throws: DIssue.self) { try history.validate() }
        let inference = InferenceRequest(id: call, model: .init(directory: URL(fileURLWithPath: "/fixture")),
                                         input: .text(.init(prompt: "q")))
        var receipt = InferenceExecutionRecord(request: inference,
            backend: .init(id: "fixture", version: "1", capabilities: [.textGeneration]), budget: 1024)
        receipt.executionStarted = true
        receipt.state = .completed
        attempt.languageEnd = .init(.completed)
        attempt.executionRecords = [receipt]
        history.sessions[0].attempts = [attempt]
        try history.validate()
        var altered = history
        altered.sessions[0].attempts[0].output = nil
        #expect(throws: DIssue.self) { try altered.validate() }
        altered = history
        altered.sessions[0].attempts[0].languageEnd = .init(.stopped)
        #expect(throws: DIssue.self) { try altered.validate() }
        altered = history
        altered.sessions[0].toolActivities?.append(ChatToolActivity(request: .generate(job)))
        #expect(throws: DIssue.self) { try altered.validate(reusing: history) }
        altered = history
        altered.sessions[0].toolActivities?[0].output = .init(projectID: UUID(), assetID: UUID(), kind: .image, sha256: String(repeating: "c", count: 64))
        #expect(throws: DIssue.self) { try altered.validate(reusing: history) }
    }

    @Test func proposalFreezesOnlyLocalChoices() throws {
        let project = UUID(), attempt = UUID()
        func ref(_ owner: UUID, _ kind: WorkflowDataKind) -> WorkflowAssetReference {
            .init(projectID: owner, assetID: UUID(), kind: kind, sha256: String(repeating: "b", count: 64))
        }
        let a = ref(project, .image), b = ref(project, .audio)
        func offer() -> ChatMediaOffer {
            .init(task: .video, operationID: "fixture.video", identity: "video:fixture", installation: ModelID(), function: "draft_video")
        }
        let installed = offer(), replacement = offer()
        let args: [String: TextJSONValue] = ["prompt": .string("  sunset  ")]
        let settings: [String: WorkflowScalar] = ["seed": .text("42"), "width": .integer(640)]
        func proposal(_ data: [String: TextJSONValue], end: TextFinishReason = .toolCalls,
                      active: [ChatMediaOffer]? = nil, frozen: [ChatMediaOffer]? = nil,
                      refs: [WorkflowAssetReference]? = nil, problem: String? = nil,
                      count: Int = 1, name: String = "draft_video", id: String = "call_1",
                      params: [String: WorkflowScalar]? = nil) -> ChatMediaGeneration? {
            let call = TextToolCall(id: id, name: name, arguments: data, validationError: problem)
            let response = TextResponse(rawText: "ignored", toolCalls: Array(repeating: call, count: count), finishReason: end)
            return .proposal(from: response, attempt: attempt, offers: frozen ?? [installed],
                             current: active ?? [installed], references: refs ?? [b, a], parameters: params ?? settings)
        }
        let p = try #require(proposal(args))
        #expect(p.sourceAttemptID == attempt && p.offer == installed && p.callID == "call_1")
        #expect(p.prompt == "  sunset  " && p.parameters == settings)
        #expect(ChatToolRequest.generate(p).parents == [b, a])
        #expect(proposal(args, active: [replacement]) == nil)
        #expect(proposal(args, active: []) == nil)
        #expect(proposal(args, frozen: [installed, replacement]) == nil)
        #expect(proposal(args, refs: [a, ref(UUID(), .video)]) == nil)
        #expect(proposal(args, refs: [a, a]) == nil)
        #expect(proposal(args, refs: [ref(project, .text)]) == nil)
        #expect(proposal(args, params: ["scale": .decimal(.nan)]) == nil)
        #expect(proposal(args, params: ["modelID": .text("image:external")]) == nil)
        #expect(proposal(args, name: "other") == nil)
        #expect(proposal(args, id: "../file") == nil)
        #expect(proposal(args, problem: "invalid") == nil)
        for n in [0, 2] { #expect(proposal(args, count: n) == nil) }
        for reason in [TextFinishReason.stop, .length, .incomplete] { #expect(proposal(args, end: reason) == nil) }
        for key in ["path", "seed", "installation", "references"] {
            var bad = args; bad[key] = .string("untrusted")
            #expect(proposal(bad) == nil)
        }
        for value in [TextJSONValue.int(1), .string(" "), .string("a\0b"), .string(String(repeating: "x", count: 65536))] {
            #expect(proposal(["prompt": value]) == nil)
        }
        var receipt = ChatToolActivity(request: .generate(p))
        receipt.status = .completed
        #expect(throws: DIssue.self) { try receipt.validate() }
        receipt.output = a
        #expect(throws: DIssue.self) { try receipt.validate() }
        receipt.output = ref(UUID(), .video)
        #expect(throws: DIssue.self) { try receipt.validate() }
        receipt.output = ref(project, .video)
        try receipt.validate()
        let restored = try JSONDecoder().decode(ChatToolActivity.self, from: JSONEncoder().encode(receipt))
        #expect(restored == receipt)
        receipt.resultJSON = "{}"
        #expect(throws: DIssue.self) { try receipt.validate() }
    }

    @Test func aGenericToolOrRemotePermissionCannotStartMedia() async throws {
        let transport = SearchWiringTransport(), (store, chat) = try await fixture(transport)
        let id = try chat.newSession()
        try chat.updateDraft("untouched", sessionID: id)
        let offer = ChatMediaOffer(task: .image, operationID: "fixture.image", identity: "image:test",
                                   installation: ModelID(), function: "draft_image")
        let request = ChatToolRequest.generate(.init(offer: offer, sourceAttemptID: UUID(),
            callID: "id", prompt: "sunset", references: [], parameters: [:]))
        var options = ChatWebOptions(); options.allowed = true; options.provider = .brave
        try chat.setWebOptions(options, sessionID: id)
        let decoded = try JSONDecoder().decode(ChatToolRequest.self, from: JSONEncoder().encode(request))
        for flag in [false, true] {
            await #expect(throws: DIssue.self) { try await chat.executeTool(decoded, sessionID: id, mcpPermission: flag) }
            await #expect(throws: DIssue.self) {
                try await decoded.execute(store: store, authorized: flag, web: .init(transport: transport), mcp: nil,
                                          search: .init(transport: transport), page: .init(transport: transport))
            }
        }
        let old = #"{"id":"00000000-0000-4000-8000-000000000001","request":{"providerSearch":{"query":"q","provider":"brave"}},"startedAt":0,"status":"completed"}"#
        let legacy = try JSONDecoder().decode(ChatToolActivity.self, from: Data(old.utf8))
        try legacy.validate()
        #expect(chat.selectedSession?.draft == "untouched")
        #expect(chat.selectedSession?.toolActivities?.isEmpty != false)
        #expect(await transport.requests().isEmpty)
        try await chat.prepareForTermination()
        try await store.close()
    }

    @Test func unauthorizedAndWrongProviderNeverSend() async throws {
        let transport = SearchWiringTransport(), (store, chat) = try await fixture(transport)
        let id = try chat.newSession()
        await #expect(throws: (any Error).self) { try await chat.executeTool(.providerSearch(query: "question", provider: .brave), sessionID: id) }
        var options = ChatWebOptions(); options.allowed = true; options.provider = .bocha
        try chat.setWebOptions(options, sessionID: id)
        await #expect(throws: (any Error).self) { try await chat.executeTool(.providerSearch(query: "question", provider: .brave), sessionID: id) }
        #expect(await transport.requests().isEmpty)
        #expect(chat.selectedSession?.toolActivities?.isEmpty != false)
        try await store.close()
    }

    @Test func searchPreviewIsTransientWhileActualPageAndAdoptionSurviveIndependentRestore() async throws {
        let transport = SearchWiringTransport(), (store, chat) = try await fixture(transport)
        let a = try chat.newSession(); try chat.updateDraft("Keep original", sessionID: a)
        let b = try chat.newSession()
        var options = ChatWebOptions(); options.allowed = true; options.provider = .brave
        try chat.setWebOptions(options, sessionID: a)
        let id = try await chat.executeTool(.providerSearch(query: "question", provider: .brave), sessionID: a)
        let hit = try #require(chat.searchResults(activityID: id, sessionID: a)?.first)
        #expect(hit.snippet == "TRANSIENT_SNIPPET_CANARY")
        #expect(chat.searchResults(activityID: id, sessionID: b) == nil)
        await #expect(throws: (any Error).self) { try await chat.attachToolResult(id, sessionID: a) }
        let record = try #require(chat.state.sessions.first(where: { $0.id == a })?.toolActivities?.first)
        #expect(record.status == .completed && record.resultJSON == nil && record.output == nil)
        let page = try await chat.executeTool(.pageRead(hit.url), sessionID: a)
        try await chat.attachToolResult(page, sessionID: a)
        #expect(chat.selectedSession?.id == b && chat.selectedSession?.attachments.isEmpty == true)
        let original = try #require(chat.state.sessions.first(where: { $0.id == a }))
        #expect(original.draft == "Keep original" && original.attachments.count == 1)
        #expect(original.attachments.first?.textSnapshot?.contains("PAGE_BODY_CANARY") == true)
        let requests = await transport.requests()
        #expect(requests.count == 2)
        #expect(requests[0].value(forHTTPHeaderField: "X-Subscription-Token") == "fixture-secret-canary")
        #expect(requests[1].value(forHTTPHeaderField: "X-Subscription-Token") == nil)
        try await chat.prepareForBackup()
        let snapshot = String(decoding: try JSONEncoder().encode(await store.chatState()), as: UTF8.self)
        #expect(!snapshot.contains("TRANSIENT_SNIPPET_CANARY") && !snapshot.contains("fixture-secret-canary"))
        let backup = store.rootURL.deletingLastPathComponent().appendingPathComponent("search.dbackup")
        _ = try await store.createBackup(at: backup)
        let destination = backup.deletingLastPathComponent().appendingPathComponent("Restored.dproject")
        _ = try await ProjectStore.restoreBackup(at: backup, to: destination)
        let restored = try await ProjectStore.open(at: destination)
        let reopened = ChatController(store: restored) { throw DIssue("Restore must not run a model") }
        await reopened.load()
        #expect(reopened.searchResults(activityID: id, sessionID: a) == nil)
        let recovered = try #require(reopened.state.sessions.first { $0.id == a })
        #expect(recovered.toolActivities?.first?.status == .completed)
        let attachment = try #require(recovered.attachments.first)
        #expect(try await restored.workflowData(attachment.reference) == Data(attachment.textSnapshot!.utf8))
        #expect(await transport.requests().count == 2)
        try await restored.close(); try await store.close()
    }

    @Test func providerChangeCancelsEnteredRequestWithoutFallback() async throws {
        let transport = SearchWiringTransport(waits: true), (store, chat) = try await fixture(transport)
        let id = try chat.newSession(); var options = ChatWebOptions(); options.allowed = true; options.provider = .brave
        try chat.setWebOptions(options, sessionID: id)
        let operation = Task { try await chat.executeTool(.providerSearch(query: "question", provider: .brave), sessionID: id) }
        var events = transport.entered.makeAsyncIterator()
        _ = try #require(await events.next())
        options.provider = .bocha; try chat.setWebOptions(options, sessionID: id)
        await #expect(throws: (any Error).self) { try await operation.value }
        #expect(!chat.isToolRunning)
        #expect(chat.selectedSession?.toolActivities?.last?.status == .cancelled)
        #expect(await transport.requests().count == 1)
        try await store.close()
    }

    @Test func automaticSearchReadsActualPageBeforeLocalModelWithoutSendingHistory() async throws {
        let transport = SearchWiringTransport(searchBody: #"{"web":{"results":[{"title":"Bad","url":"file:///private","description":"REJECTED_CANARY"},{"title":"Good","url":"https://example.com/source","description":"TRANSIENT_SNIPPET_CANARY"}]}}"#), engine = SearchAnswerEngine()
        let (store, chat, id) = try await generationFixture(transport, engine: engine)
        try chat.setSystemPrompt("PRIVATE_SYSTEM_CANARY", sessionID: id)
        try chat.updateDraft("visible question", sessionID: id)
        var options = ChatWebOptions(); options.allowed = true; options.automaticSearch = true; options.provider = .brave
        try chat.setWebOptions(options, sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        let requests = await transport.requests()
        #expect(requests.count == 2)
        let searchRecord = try #require(chat.selectedSession?.toolActivities?.first)
        #expect(chat.searchResponse(activityID: searchRecord.id, sessionID: id)?.rejectedCount == 1)
        #expect(URLComponents(url: requests[0].url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value == "visible question")
        #expect(!requests.contains { $0.url!.absoluteString.contains("PRIVATE_SYSTEM_CANARY") })
        #expect(await engine.requests.count == 1)
        let attempt = try #require(chat.selectedSession?.attempts.last)
        #expect(attempt.status == .completed && attempt.rawText == "Local model answer")
        #expect(attempt.messagesJSON.contains("PAGE_BODY_CANARY"))
        // Decode both serialization layers instead of treating JSON slash escaping as missing provenance.
        let pageRecord = try #require(chat.selectedSession?.toolActivities?.first { if case .pageRead = $0.request { true } else { false } })
        let pageSource = try JSONDecoder().decode(ChatWebPageSource.self, from: Data(try #require(pageRecord.resultJSON).utf8))
        #expect(pageSource.url.absoluteString == "https://example.com/source")
        let messages = try #require(JSONSerialization.jsonObject(with: Data(attempt.messagesJSON.utf8)) as? [[String: Any]])
        let content = messages.flatMap { $0["parts"] as? [[String: Any]] ?? [] }.compactMap { $0["text"] as? String }.joined(separator: "\n")
        #expect(content.contains(try #require(pageRecord.resultJSON)))
        #expect(!attempt.messagesJSON.contains("TRANSIENT_SNIPPET_CANARY") && !attempt.messagesJSON.contains("fixture-secret-canary"))
        #expect(!attempt.messagesJSON.contains("REJECTED_CANARY"))
        try await chat.flush()
        #expect(!String(decoding: try JSONEncoder().encode(await store.chatState()), as: UTF8.self).contains("REJECTED_CANARY"))
        try await store.close()
    }

    @Test func allRejectedAndZeroResultsKeepFilteringFactsAndContinueOneModelCall() async throws {
        for body in [#"{"web":{"results":[{},null]}}"#, #"{"web":{"results":[]}}"#] {
            let transport = SearchWiringTransport(searchBody: body)
            let engine = SearchAnswerEngine()
            let (store, chat, id) = try await generationFixture(transport, engine: engine)
            try chat.updateDraft("original question", sessionID: id)
            var options = ChatWebOptions(); options.allowed = true; options.automaticSearch = true; options.provider = .brave
            try chat.setWebOptions(options, sessionID: id)
            try await chat.send(sessionID: id); await chat.waitForCompletion()
            let activity = try #require(chat.selectedSession?.toolActivities?.last)
            let preview = try #require(chat.searchResponse(activityID: activity.id, sessionID: id))
            #expect(preview.rejectedCount == (body.contains("null") ? 2 : 0))
            #expect(preview.allRejected == body.contains("null"))
            #expect(await transport.requests().count == 1)
            #expect(await engine.requests.count == 1)
            let attempt = try #require(chat.selectedSession?.attempts.last)
            #expect(attempt.automaticSearch?.outcome == .noResults)
            #expect(attempt.automaticSearch?.generationStarted == true)
            #expect(attempt.messagesJSON.contains("Do not claim this request was verified by web search"))
            #expect(chat.selectedSession?.messages.first?.text == "original question")
            #expect(activity.status == .completed && activity.resultJSON == nil)
            try await store.close()
        }
    }

    @Test func closingSessionWhileCredentialWaitsPreventsNetworkAndLateResults() async throws {
        for action in 0..<3 {
            let transport = SearchWiringTransport(), gate = SearchCredentialGate()
            let (store, chat) = try await fixture(transport, credential: { _ in await gate.credential() })
            let id = try chat.newSession(); var options = ChatWebOptions(); options.allowed = true; options.provider = .brave
            try chat.setWebOptions(options, sessionID: id)
            let operation = Task { try await chat.executeTool(.providerSearch(query: "question", provider: .brave), sessionID: id) }
            var events = gate.entered.makeAsyncIterator()
            _ = try #require(await events.next())
            if action == 0 { try chat.archive(id) }
            else if action == 1 { try chat.setArchived(true, sessionID: id) }
            else { try chat.setDeleted(true, sessionID: id) }
            await gate.release()
            await #expect(throws: (any Error).self) { try await operation.value }
            #expect(await transport.requests().isEmpty)
            let record = try #require(chat.state.sessions.first { $0.id == id }?.toolActivities?.last)
            #expect(record.status == .cancelled)
            #expect(chat.searchResults(activityID: record.id, sessionID: id) == nil)
            #expect(!chat.isToolRunning)
            try await store.close()
        }
    }

    @Test func failedAutomaticSearchContinuesOnceAndNoticeSurvivesReopen() async throws {
        for (failure, emitsDelta) in [(SearchWiringTransport.Failure.searchHTTP, true), (.pageHTTP, true), (.timeout, true), (.searchHTTP, false)] {
            let transport = SearchWiringTransport(failure: failure), engine = SearchAnswerEngine(emitsDelta: emitsDelta)
            let (store, chat, id) = try await generationFixture(transport, engine: engine)
            try chat.setSystemPrompt("Keep the user's system instructions", sessionID: id)
            try chat.updateDraft("original question", sessionID: id)
            var options = ChatWebOptions(); options.allowed = true; options.automaticSearch = true; options.provider = .brave
            try chat.setWebOptions(options, sessionID: id)
            try await chat.send(sessionID: id); await chat.waitForCompletion()
            #expect(await engine.requests.count == 1)
            let session = try #require(chat.selectedSession), attempt = try #require(session.attempts.last)
            let failedTool = try #require(session.toolActivities?.last)
            #expect(failedTool.status == .failed)
            #expect(failedTool.remoteRequestSent == nil && failedTool.remoteOutcomeUnconfirmed == nil)
            #expect(attempt.status == .completed)
            #expect(session.messages.filter { $0.role == .user }.map(\.text) == ["original question"])
            #expect(session.systemPrompt == "Keep the user's system instructions")
            #expect(attempt.automaticSearch?.outcome == .failed)
            #expect(attempt.automaticSearch?.generationStarted == true)
            #expect(attempt.automaticSearch?.issueCode != nil)
            #expect(attempt.messagesJSON.contains("D request source status"))
            #expect(!attempt.messagesJSON.contains("not source text"))
            #expect(!attempt.messagesJSON.contains("TRANSIENT_SNIPPET_CANARY"))
            #expect(session.attachments.isEmpty)
            try await chat.flush()
            let root = store.rootURL
            try await store.close()
            let reopenedStore = try await ProjectStore.open(at: root)
            let reopened = ChatController(store: reopenedStore) { throw DIssue("Reopen must not infer") }
            await reopened.load()
            #expect(reopened.selectedSession?.attempts.last?.automaticSearch == attempt.automaticSearch)
            #expect(reopened.selectedSession?.toolActivities?.first { $0.id == failedTool.id } == failedTool)
            #expect(await engine.requests.count == 1)
            try await reopenedStore.close()
        }
    }

    @Test func failedSearchPreservesManualReferenceAndSaveRetryNeverQueriesOrInfersAgain() async throws {
        let transport = SearchWiringTransport(failure: .searchHTTP), engine = SearchAnswerEngine()
        let (store, chat, id) = try await generationFixture(transport, engine: engine)
        let reference = try await store.publishWorkflowAsset(data: Data("MANUAL_REFERENCE_CANARY".utf8),
            mediaType: "text/plain", name: "User-owned reference", operationID: "d.asset.import").record.reference
        _ = try await chat.addAttachment(reference, name: "User-owned reference", sessionID: id)
        try chat.updateDraft("original question", sessionID: id)
        var options = ChatWebOptions(); options.allowed = true; options.automaticSearch = true; options.provider = .brave
        try chat.setWebOptions(options, sessionID: id)
        let obstruction = store.rootURL.appendingPathComponent("WorkflowAssets")
        let permissions = try #require(FileManager.default.attributesOfItem(atPath: obstruction.path)[.posixPermissions])
        defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: obstruction.path) }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: obstruction.path)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        let attempt = try #require(chat.selectedSession?.attempts.last)
        try #require(chat.pendingSaveAttemptID == attempt.id)
        #expect(attempt.automaticSearch?.outcome == .failed && attempt.messagesJSON.contains("MANUAL_REFERENCE_CANARY"))
        #expect(chat.selectedSession?.messages.filter { $0.role == .user }.count == 1)
        #expect(chat.selectedSession?.messages.first { $0.role == .user }?.attachments.first?.reference == reference)
        #expect(await engine.requests.count == 1)
        #expect(await transport.requests().count == 1)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: obstruction.path)
        await chat.retrySave(); await chat.retrySave()
        #expect(chat.pendingSaveAttemptID == nil && chat.selectedSession?.attempts.last?.status == .completed)
        #expect(chat.selectedSession?.attempts.last?.automaticSearch == attempt.automaticSearch)
        #expect(await engine.requests.count == 1)
        #expect(await transport.requests().count == 1)
        try await chat.flush(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        #expect(try await reopened.chatState().sessions.first?.attempts.last?.automaticSearch == attempt.automaticSearch)
        #expect(try await reopened.workflowData(reference) == Data("MANUAL_REFERENCE_CANARY".utf8))
        try await reopened.close()
    }

    @Test func cancelledOrChangedPreparationNeverContinuesEvenIfSelectionReturns() async throws {
        for action in 0..<8 {
            let transport = SearchWiringTransport(), engine = SearchAnswerEngine(), gate = SearchCredentialGate()
            let (store, chat, id) = try await generationFixture(transport, engine: engine, credential: { _ in await gate.credential() })
            let other = try chat.newSession(); try chat.selectSession(id)
            try chat.updateDraft("original question", sessionID: id)
            var options = ChatWebOptions(); options.allowed = true; options.automaticSearch = true; options.provider = .brave
            try chat.setWebOptions(options, sessionID: id)
            let operation = Task { try await chat.send(sessionID: id) }
            var events = gate.entered.makeAsyncIterator(); _ = try #require(await events.next())
            #expect(chat.canStopGeneration && chat.isBusy)
            var cancellation: Task<Void, Never>?
            switch action {
            case 0: cancellation = Task { await chat.cancel() }; await Task.yield()
            case 1: try chat.selectSession(other); try chat.selectSession(id)
            case 2: try chat.updateDraft("changed", sessionID: id)
            case 3: options.allowed = false; options.automaticSearch = false; try chat.setWebOptions(options, sessionID: id)
            case 4: try chat.archive(id)
            case 5: try chat.setDeleted(true, sessionID: id)
            default:
                options.automaticSearch = false
                try chat.setWebOptions(options, sessionID: id)
                if action == 7 {
                    options.automaticSearch = true
                    try chat.setWebOptions(options, sessionID: id)
                }
            }
            await gate.release()
            await #expect(throws: (any Error).self) { try await operation.value }
            await cancellation?.value
            #expect(await transport.requests().isEmpty, "No external request for action \(action)")
            #expect(await engine.requests.isEmpty)
            let target = try #require(chat.state.sessions.first { $0.id == id })
            #expect(target.messages.isEmpty && target.attempts.isEmpty)
            #expect(!chat.canStopGeneration && !chat.isCancelling)
            try await store.close()
        }
    }

    @Test func transientResultsCannotBeSmuggledIntoPersistentActivity() throws {
        var record = ChatToolActivity(request: .providerSearch(query: "q", provider: .brave))
        record.status = .completed
        try record.validate()
        record.resultJSON = "[]"
        #expect(throws: (any Error).self) { try record.validate() }
        var legacy = ChatWebOptions(); legacy.allowed = true; legacy.automaticSearch = true
        let encoded = try JSONEncoder().encode(legacy)
        #expect(try JSONDecoder().decode(ChatWebOptions.self, from: encoded).provider == nil)
        let old = Data(#"{"allowed":true,"automaticSearch":true,"language":"zh"}"#.utf8)
        #expect(try JSONDecoder().decode(ChatWebOptions.self, from: old).provider == nil)
    }

    @Test func replayAndComparePreserveSearchSourceWithoutNetworkEvents() async throws {
        for outcome in [ChatReusedSearchSource.failed, .noResults, .included] {
            let transport = SearchWiringTransport(searchBody: outcome == .noResults ? #"{"web":{"results":[]}}"# : nil,
                                                  failure: outcome == .failed ? .searchHTTP : nil)
            let engine = SearchAnswerEngine()
            let (store, chat, id) = try await generationFixture(transport, engine: engine)
            var options = ChatWebOptions()
            options.allowed = true; options.automaticSearch = true; options.provider = .brave
            try chat.setWebOptions(options, sessionID: id)
            try chat.updateDraft("Frozen source fixture", sessionID: id)
            try await chat.send(sessionID: id); await chat.waitForCompletion()
            let firstSession = try #require(chat.selectedSession)
            let original = try #require(firstSession.attempts.first)
            let networkCalls = await transport.requests().count
            try await chat.reproduce(original.id, sessionID: id); await chat.waitForCompletion()
            let replay = try #require(chat.selectedSession?.attempts.last)
            try await chat.compare(replay.id, configuration: original.node, sessionID: id); await chat.waitForCompletion()
            let saved = try #require(chat.selectedSession)
            #expect(saved.attempts.count == 3 && saved.attempts.first == original)
            #expect(saved.toolActivities == firstSession.toolActivities)
            #expect(await engine.requests.count == 3)
            #expect(await transport.requests().count == networkCalls)
            try await chat.flush()
            let url = store.rootURL
            try await store.close()
            let reopened = try await ProjectStore.open(at: url)
            let owner = ChatController(store: reopened) { throw DIssue("Cold read must not execute") }
            await owner.load()
            let loaded = try #require(owner.selectedSession)
            for derived in loaded.attempts.dropFirst() {
                #expect(derived.automaticSearch == nil && derived.messagesJSON == original.messagesJSON && derived.inputs == original.inputs)
                #expect(owner.reusedSearchSource(derived, in: loaded) == outcome)
            }
            #expect(owner.reusedSearchSource(original, in: loaded) == nil)
            var orphan = replay; orphan.replayedAttemptID = UUID()
            #expect(owner.reusedSearchSource(orphan, in: loaded) == .unavailable)
            orphan.replayedAttemptID = orphan.id
            #expect(owner.reusedSearchSource(orphan, in: loaded) == .unavailable)
            var alternate = loaded
            alternate.attempts[0] = ChatAttempt(id: UUID(), sessionID: id, userMessageID: original.userMessageID,
                assistantMessageID: original.assistantMessageID, node: original.node, messagesJSON: original.messagesJSON,
                inputs: original.inputs, systemPrompt: original.systemPrompt)
            #expect(owner.transcriptAttempt(alternate.attempts[0].id, in: loaded) == nil)
            #expect(owner.transcriptAttempt(alternate.attempts[0].id, in: alternate) == alternate.attempts[0])
            try await reopened.close()
        }
    }

    @Test func ordinaryRegenerationUsesCurrentSettingsAndCancelledComparisonCannotLaunch() async throws {
        let transport = SearchWiringTransport(failure: .searchHTTP), engine = SearchAnswerEngine()
        let (store, chat, id) = try await generationFixture(transport, engine: engine)
        var options = ChatWebOptions(); options.provider = .brave; options.allowed = true; options.automaticSearch = true
        try chat.setWebOptions(options, sessionID: id); try chat.updateDraft("Original question", sessionID: id)
        try await chat.send(sessionID: id); await chat.waitForCompletion()
        let original = try #require(chat.selectedSession?.attempts.first)
        let count = await transport.requests().count
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await chat.compare(original.id, configuration: original.node, sessionID: id)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(await engine.requests.count == 1 && !chat.canStopGeneration)
        try chat.setSystemPrompt("New response rule", sessionID: id)
        try await chat.regenerate(original.userMessageID, sessionID: id); await chat.waitForCompletion()
        let session = try #require(chat.selectedSession), fresh = try #require(session.attempts.last)
        #expect(fresh.id != original.id && fresh.systemPrompt == "New response rule")
        #expect(chat.reusedSearchSource(fresh, in: session) == nil && fresh.automaticSearch == nil)
        #expect(await transport.requests().count == count)
        #expect(await engine.requests.count == 2)
        try await store.close()
    }

    @Test func historicalCodeAnswerAndNewBranchKeepOriginalVersions() async throws {
        let code = "## 历史代码 / Historical code\n\nSynthetic review content.\n\n" +
            String(repeating: "A paragraph before the code. 中文与符号。\n\n", count: 3) +
            "```swift\n" + (1...45).map { "let sample\($0) = \"历史代码 row \($0)\"\n" }.joined() +
            "```\n\nHistorical answer end."
        let engine = SearchAnswerEngine(answers: [code, "Latest synthetic answer. Previous code remains in history."])
        let transport = SearchWiringTransport()
        let (store, chat, id) = try await generationFixture(transport, engine: engine)
        try chat.rename(id, title: "B9 historical code and focus")
        for text in ["Historical user question", "Later user question"] {
            try chat.updateDraft(text, sessionID: id)
            try await chat.send(sessionID: id); await chat.waitForCompletion()
        }
        let original = try #require(chat.selectedSession)
        #expect(original.messages.count == 4 && original.attempts.count == 2)
        #expect(original.attempts.first?.response?.finalText == code)
        #expect(original.attempts.allSatisfy { $0.status == .completed })
        try await chat.flush()
        let backup = store.rootURL.deletingLastPathComponent().appendingPathComponent("NativeHistory.dbackup")
        _ = try await store.createBackup(at: backup)
        print("B9_HISTORY_NATIVE_BACKUP=\(backup.path)")
        let old = original.messages[0]
        let replacement = try chat.editUserMessage(old.id, text: "Edited historical question", sessionID: id)
        #expect(replacement != old.id)
        let edited = try #require(chat.selectedSession)
        #expect(edited.messages.contains(old))
        #expect(edited.attempts == original.attempts)
        #expect(edited.selectedLeafID == replacement)
        #expect(await engine.requests.count == 2)
        #expect(await transport.requests().isEmpty)
        try await chat.flush(); try await store.close()
        let reopened = try await ProjectStore.open(at: store.rootURL)
        let saved = try await reopened.chatState()
        #expect(saved.sessions.first?.attempts == original.attempts)
        #expect(saved.sessions.first?.selectedLeafID == replacement)
        try await reopened.close()
    }

    private func generationFixture(_ transport: SearchWiringTransport, engine: SearchAnswerEngine,
                                   credential: @escaping @Sendable (ChatSearchProvider) async throws -> String = { _ in "fixture-secret-canary" }) async throws -> (ProjectStore, ChatController, UUID) {
        let parent = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).appendingPathComponent("AutomaticSearch-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: parent.appendingPathComponent("Search.dproject"), name: "Automatic search")
        let runtime = WorkbenchSession(engine: engine, backendID: "fixture", status: {
            .init(activeRunID: nil, phase: nil, queuedRunIDs: [])
        }, shutdown: {}, cleanup: {}, validateModel: { _ in }, textBackendID: "fixture.text")
        let chat = ChatController(store: store, searchClient: .init(transport: transport), pageClient: .init(transport: transport), searchCredential: credential) {
            WorkflowServices(store: store, session: runtime) { _, identity in
                .init(identity: identity, reference: .init(directory: parent, revision: identity),
                      backendID: "fixture.text", operationID: WorkflowModelRoutes.qwen35,
                      textCapability: .init(maximumPromptTokens: 8192, maximumOutputTokens: 1024, profile: TextExecutionCapability.qwen35VLMProfile))
            }
        }
        await chat.load(); let id = try chat.newSession()
        var node = try #require(WorkflowRegistry.standard.operation(WorkflowModelRoutes.qwen35)?.definition.makeNode())
        node.parameters["modelID"] = .text("text:fixture"); node.parameters["maximumPromptTokens"] = .integer(8192)
        // Match the controlled engine used by this fixture, independently of catalog defaults.
        node.parameters["maximumOutputTokens"] = .integer(256)
        try chat.updateConfiguration(node, sessionID: id)
        return (store, chat, id)
    }

    private func fixture(_ transport: SearchWiringTransport, credential: @escaping @Sendable (ChatSearchProvider) async throws -> String = { _ in "fixture-secret-canary" }) async throws -> (ProjectStore, ChatController) {
        let parent = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).appendingPathComponent("SearchWiring-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let store = try await ProjectStore.create(at: parent.appendingPathComponent("Search.dproject"), name: "Search fixture")
        let chat = ChatController(store: store, searchClient: .init(transport: transport), pageClient: .init(transport: transport),
                                  searchCredential: credential) { throw DIssue("Explicit search must not run a model") }
        await chat.load(); return (store, chat)
    }
}
