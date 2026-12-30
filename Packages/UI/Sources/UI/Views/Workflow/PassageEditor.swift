import DWorkbench
import SwiftUI

/// Selection and comparison belong to this exact, read-only viewer generation.
/// Quick owns inference, including stop, save failure and the immutable run.
@MainActor struct PassageEditor: View {
    let session: WorkflowViewerSession
    let displayed, query: String
    let next: Int
    @Environment(\.dLanguageStore) private var language
    @Environment(\.workflowViewerModel) private var model
    private var resolved: QuickGenerationController? {
        guard let owner = session.owner, !owner.isTemporaryChatWorkspace, model?.projectSession === owner,
              let engine = owner.projectQuick ?? model?.workspaceQuick, engine.store === session.store else { return nil }
        return engine
    }
    @State private var original: TextDraftDocument?
    @State private var bodyOnly = false
    @State private var range = NSRange(location: 0, length: 0)
    @State private var proposal: TextRewriteSelection?
    @State private var instruction = ""
    @State private var manual: String?
    @State private var run: UUID?
    @State private var accepted: String?
    @State private var saved: UUID?
    @State private var savedRevision: UUID?
    @State private var issue: DIssue?
    @State private var writing = false
    @State private var stamp: UUID?
    @State private var epoch: UInt64?
    @State private var generation: UUID?
    @State private var dispatched: QuickGenerationController?

    private var current: Bool {
        session.generation == generation && !session.suspended && session.ownerIsCurrent
    }
    private var pending: QuickRunRecord? {
        guard let run else { return nil }
        return dispatched?.state.runs.first { $0.id == run }
    }
    private var waiting: Bool {
        if let run, let quick = dispatched {
            return run == quick.activeRunID || run == quick.pendingSaveRunID || pending?.status == .running
        }
        return false
    }
    private var selection: TextRewriteSelection? {
        guard let original, bodyOnly, range.length > 0 else { return nil }
        return try? TextRewriteSelection(document: original, range: range)
    }
    private func title(_ key: String) -> String { workflowText(language, "passage." + key) }
    private var value: String { accepted ?? (bodyOnly ? original?.text : nil) ?? displayed }

    private func source() async throws -> String {
        guard session.owner?.isTemporaryChatWorkspace == false,
              session.target.runtimeSource == nil || session.exactRecord != nil else {
            throw DIssue(code: "container.issue.targetChanged")
        }
        if let token = session.target.resource {
            return try await session.store.readOnlyAsset(token).rewriteBody()
        }
        if let ref = session.target.value?.asset {
            return try await session.store.readOnlyAsset(id: ref.assetID, reference: ref).rewriteBody()
        }
        if case .data(.text(let text)) = session.target.value { return text }
        throw DIssue(code: "workflow.preview.invalidText")
    }

    var body: some View {
        VStack(alignment: .leading) {
            WorkflowViewerText(text: value, query: query, next: next, onSelection: { selected in
                if current && proposal == nil && accepted == nil { range = selected }
            })
            if let original, let owner = session.owner {
                controls(original, owner)
            }
            if let issue {
                WorkbenchIssueText(raw: issue.reason, key: issue.code, arguments: issue.arguments ?? [:])
            }
        }
        .workbenchPanelProtection(isDirty: accepted != nil && saved == nil, isSaving: writing)
        .task {
            generation = session.generation
            guard let raw = try? await source(), current, !Task.isCancelled,
                  let doc = try? TextDraftDocument(text: raw) else { return }
            original = doc
            bodyOnly = raw.utf8.elementsEqual(displayed.utf8)
        }
        .task(id: Ready(id: run, state: pending?.status.rawValue, waiting: waiting, blocked: dispatched?.saveIssue != nil)) {
            await readAnswer()
        }
    }

    private struct Ready: Equatable {
        let id: UUID?
        let state: String?
        let waiting, blocked: Bool
    }
    @State private var answer: String?

    @ViewBuilder private func controls(_ source: TextDraftDocument, _ owner: ProjectSession) -> some View {
        if accepted != nil {
            if let saved {
                HStack {
                    Text(title("saved"))
                    if let text = owner.text, text.editor.document.id == saved,
                       text.editor.document.revision == savedRevision, text.canUndo {
                        Button(title("undo")) {
                            guard current, session.canRead, owner.navigationEpoch == epoch, owner.text === text,
                                text.editor.document.revision == savedRevision, text.canUndo else { return }
                            writing = true
                            text.undo()
                            accepted = text.editor.document.text
                            Task {
                                defer { writing = false }
                                do { try await text.flush() } catch { fail(error) }
                            }
                        }.disabled(writing)
                    }
                }
            }
            else {
                HStack {
                    Text(title("pending"))
                    Button(title("undo")) {
                        if session.pendingPassage == generation { session.pendingPassage = nil }
                        accepted = nil; answer = nil; range = .init(location: 0, length: 0); discard()
                    }
                    Button(title("save")) { commit(source, owner) }
                }.disabled(writing)
            }
        } else if let proposal {
            if let answer {
                HStack {
                    compare(title("selected"), proposal.selectedText)
                    compare(title("new"), answer)
                }
                HStack {
                    Button(title("use")) {
                        do {
                            guard current, session.canRead, epoch == owner.navigationEpoch else {
                                throw DIssue(code: "container.issue.targetChanged")
                            }
                            accepted = try proposal.replacing(in: source, with: answer)
                            session.pendingPassage = generation
                        } catch { fail(error) }
                    }
                    Button(title("decline"), action: discard)
                }
            } else if let run, let quick = dispatched {
                if quick.pendingSaveRunID == run || (quick.pendingSaveRunID == nil && quick.saveIssue != nil) {
                    let failure = quick.saveIssue ?? pending?.issue ?? ""
                    WorkbenchIssueText(raw: failure, key: quick.saveIssueCode ?? pending?.issueCode ?? "workflow.stepStatus.failed", arguments: quick.saveIssue == nil ? pending?.issueArguments ?? [:] : quick.saveIssueArguments)
                    Button(title("saveRetry")) {
                        Task {
                            guard current, quick === resolved, !quick.isRunning,
                                  quick.pendingSaveRunID == run || (quick.pendingSaveRunID == nil && quick.saveIssue != nil) else { return }
                            await quick.retrySave()
                        }
                    }.disabled(quick.isRunning)
                } else if waiting {
                    Button(title("stop")) { quick.requestStop(for: run) }.disabled(quick.activeRunID != run || quick.isCancelling)
                } else if let pending, pending.status != .completed {
                    WorkbenchIssueText(raw: pending.issue ?? "", key: pending.issueCode ?? "workflow.stepStatus.failed",
                                       arguments: pending.issueArguments ?? [:])
                }
                if !waiting { Button(title("decline"), action: discard) }
            } else {
                let choice = owner.workflowSelection(operation: "d.text.rewrite", manual: manual)
                let choices = owner.explicitModelChoices.filter {
                    $0.kind == .text && WorkflowModelRoutes.permitsSelection(operationID: "d.text.rewrite", modelID: $0.id)
                }
                if !choices.isEmpty {
                    Picker(workflowText(language, "modelManagement.local.chooseModel"),
                           selection: Binding(get: { manual ?? choice.identity ?? "" }, set: { manual = $0 })) {
                        if choice.identity == nil { Text("—").tag("") }
                        ForEach(choices) { m in
                            Text(m.displayNameKey.map { workflowText(language, $0) } ?? m.displayName).tag(m.id)
                        }
                    }
                }
                if let code = choice.blockerCode { WorkbenchIssueText(raw: "", key: code) }
                HStack {
                    TextField(title("direction"), text: $instruction)
                    Button(title("submit")) { launch(proposal, owner, choice) }
                        .disabled(writing || choice.blocker != nil || choice.installation == nil ||
                            instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button(title("decline"), action: discard).disabled(writing)
                }
            }
        } else {
            HStack {
                if !source.text.utf8.elementsEqual(displayed.utf8) {
                    Toggle(title("body"), isOn: $bodyOnly).onChange(of: bodyOnly) { range = .init(location: 0, length: 0) }
                }
                if let selection {
                    Button(title("start")) { proposal = selection; issue = nil }
                        .disabled(!current || !session.canRead)
                        .accessibilityIdentifier("viewer-passage-rewrite")
                }
            }
        }
    }

    private func compare(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading) {
            Text(label)
            ScrollView { Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
        }.frame(maxWidth: .infinity, maxHeight: 165)
    }
    private func fail(_ error: any Error) { issue = DIssue(presenting: error, fallbackCode: "workflow.stepStatus.failed") }
    private func discard() {
        stamp = nil; proposal = nil; run = nil; dispatched = nil; answer = nil; issue = nil
    }
    private func launch(_ selected: TextRewriteSelection, _ owner: ProjectSession, _ choice: WorkflowModelResolution) {
        guard !writing, let identity = choice.identity, let installation = choice.installation else { return }
        let ticket = UUID(), request = instruction
        epoch = owner.navigationEpoch; stamp = ticket; writing = true; issue = nil
        Task { @MainActor in
            defer { writing = false }
            do {
                if resolved == nil, !owner.isTemporaryChatWorkspace { await owner.enableProjectQuick() }
                let fresh = owner.workflowSelection(operation: "d.text.rewrite", manual: manual)
                guard current, session.canRead, stamp == ticket, choice == fresh, fresh.blocker == nil,
                      epoch == owner.navigationEpoch, let quick = resolved, quick.store === session.store,
                      proposal == selected, let original,
                      try await source().utf8.elementsEqual(original.text.utf8), current, session.canRead,
                      stamp == ticket, owner.navigationEpoch == epoch, resolved === quick,
                      owner.workflowSelection(operation: "d.text.rewrite", manual: manual) == choice,
                      instruction.utf8.elementsEqual(request.utf8) else {
                    throw DIssue(code: "container.issue.targetChanged")
                }
                let id = try quick.startPassage(selected, instruction: instruction, identity: identity, installation: installation)
                dispatched = quick; run = id
            } catch { fail(error) }
        }
    }
    private func readAnswer() async {
        guard let record = pending, record.status == .completed, !waiting, answer == nil, let quick = dispatched,
              quick.saveIssue == nil, let ref = record.outputs["output"]?.asset else { return }
        do {
            let body = try await session.store.readOnlyAsset(id: ref.assetID, reference: ref).rewriteBody()
            try Task.checkCancellation()
            guard current, run == record.id, resolved === quick, epoch == session.owner?.navigationEpoch else {
                throw DIssue(code: "container.issue.targetChanged")
            }
            answer = body
        } catch { if !Task.isCancelled { fail(error) } }
    }
    private func commit(_ doc: TextDraftDocument, _ owner: ProjectSession) {
        guard !writing, let epoch, let proposal, let answer, let stamp else { return }
        writing = true; issue = nil
        Task { @MainActor in
            defer { writing = false }
            do {
                guard try await source().utf8.elementsEqual(doc.text.utf8), session.canRead else {
                    throw DIssue(code: "container.issue.targetChanged")
                }
                guard let generation, current else { throw DIssue(code: "container.issue.targetChanged") }
                session.savingPassage = generation
                defer { if session.savingPassage == generation { session.savingPassage = nil } }
                let text = try await owner.createRewrittenDocument(name: title("copy"), source: doc,
                    selection: proposal, replacement: answer, expected: session.store,
                    epoch: epoch, current: { current && self.stamp == stamp })
                saved = text.editor.document.id
                savedRevision = text.editor.document.revision
                if session.pendingPassage == generation { session.pendingPassage = nil }
                self.epoch = owner.navigationEpoch
            } catch { fail(error) }
        }
    }
}
